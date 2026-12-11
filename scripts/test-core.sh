#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$REPO_DIR/.build/backhop-release"
CACHE_DIR="${TMPDIR:-/tmp}/backhop-clang-cache"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

if [[ ! -f "$BUILD_DIR/BackhopCore.swiftmodule" ]]; then
  "$REPO_DIR/scripts/build-app.sh"
fi

TEST_BIN="$BUILD_DIR/backhop-core-test"
export CLANG_MODULE_CACHE_PATH="$CACHE_DIR"
export SWIFT_DRIVER_CLANG_MODULE_CACHE_PATH="$CACHE_DIR"

swiftc \
  -target "$TARGET" \
  -swift-version 5 \
  -I "$BUILD_DIR" \
  -L "$BUILD_DIR" \
  -lBackhopCore \
  -Xlinker -rpath -Xlinker "$BUILD_DIR" \
  -o "$TEST_BIN" \
  - <<'SWIFT'
import Foundation
import BackhopCore

func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

// 1. Multi-hop ProxyJump + ProxyCommand + wildcard inheritance
let cfg = """
Host company
    HostName 100.124.65.70
    User rufeng
    Port 22

Host cloud-dev
    HostName rf-dev.company.lan
    User santu
    ProxyJump company

Host gpu-inner
    HostName 10.0.1.9
    ProxyJump company,cloud-dev

Host legacy-box
    HostName 10.0.2.5
    ProxyCommand ssh -W %h:%p company

Host *
    User devops
    Port 2222
"""
let topo = SSHConfigParser.parse(configText: cfg)
expect(topo.nodes.map(\.id) == ["local", "company", "cloud-dev", "gpu-inner", "legacy-box"], "node order mismatch")
expect(topo.node(id: "company")?.user == "rufeng", "company user")
expect(topo.node(id: "gpu-inner")?.user == "devops", "wildcard user")
expect(topo.node(id: "gpu-inner")?.port == 2222, "wildcard port")
let edges = Set(topo.staticEdges.map(\.id))
expect(edges.contains("local->company"), "edge local->company")
expect(edges.contains("company->cloud-dev"), "edge company->cloud-dev")
expect(edges.contains("cloud-dev->gpu-inner"), "edge cloud-dev->gpu-inner")
expect(edges.contains("company->legacy-box"), "edge company->legacy-box")

// 2. Allocated port parser
let sampleErr = "Warning: added key\nAllocated port 43891 for remote forward to 127.0.0.1:22\n"
expect(RelayErrorClassifier.parseAllocatedRemotePort(from: sampleErr) == 43891, "allocated port")
expect(RelayErrorClassifier.parseAllocatedRemotePort(from: "remote port forwarding failed") == nil, "nil on failure")

// 3. Error classifier
expect(RelayErrorClassifier.classify(stderr: "Error: remote port forwarding failed").contains("AllowTcpForwarding"), "forwarding err")
expect(RelayErrorClassifier.classify(stderr: "Permission denied (publickey).").contains("ssh-agent"), "auth err")

// 4. Loopback port allocator
let p = try LoopbackPortHelper.allocateFreeLoopbackPort()
expect(p > 1024 && p <= 65535, "allocated loopback port \(p)")

// 5. Relay command & TTL formatting
let now = Date(timeIntervalSince1970: 1_700_000_000)
let link = RelayLink(
    consumerId: "cloud-dev",
    consumerName: "cloud-dev",
    providerId: "company",
    providerName: "company",
    providerUser: "rufeng",
    remotePort: 51234,
    createdAt: now,
    expiresAt: now.addingTimeInterval(1800),
    state: .active
)
expect(link.sshCommand == "ssh -p 51234 rufeng@127.0.0.1", "ssh command")
expect(link.scpCommand == "scp -P 51234 rufeng@127.0.0.1:/path/to/file .", "scp command")
expect(link.formattedRemaining(at: now) == "30m", "30m format")
expect(!link.isLowTTL(at: now) && link.isLowTTL(at: now.addingTimeInterval(1700)), "low TTL")

print("ALL 5 BACKHOP CORE TESTS PASSED!")
SWIFT

"$TEST_BIN"
