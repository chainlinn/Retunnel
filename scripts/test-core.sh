#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_BUILD="$REPO_DIR/.build/retunnel-test"
CACHE_DIR="${TMPDIR:-/tmp}/retunnel-clang-cache"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

rm -rf "$TEST_BUILD"
mkdir -p "$TEST_BUILD" "$CACHE_DIR"

export CLANG_MODULE_CACHE_PATH="$CACHE_DIR"
export SWIFT_DRIVER_CLANG_MODULE_CACHE_PATH="$CACHE_DIR"

# Always compile fresh RetunnelCore from current sources (never links stale dylib!)
swiftc \
  -parse-as-library \
  -target "$TARGET" \
  -swift-version 5 \
  -module-name RetunnelCore \
  -emit-module \
  -emit-module-path "$TEST_BUILD/RetunnelCore.swiftmodule" \
  -emit-library \
  -o "$TEST_BUILD/libRetunnelCore.dylib" \
  -Xlinker -install_name -Xlinker "@rpath/libRetunnelCore.dylib" \
  -framework AppKit \
  -framework CryptoKit \
  "$REPO_DIR"/Sources/RetunnelCore/*.swift

TEST_BIN="$TEST_BUILD/retunnel-core-test"
swiftc \
  -target "$TARGET" \
  -swift-version 5 \
  -I "$TEST_BUILD" \
  -L "$TEST_BUILD" \
  -lRetunnelCore \
  -Xlinker -rpath -Xlinker "$TEST_BUILD" \
  -o "$TEST_BIN" \
  - <<'SWIFT'
import Foundation
import RetunnelCore

func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

// 1. Pre-Host global defaults + Host local namespace safety + ProxyJump/ProxyCommand precedence
let cfg = """
User globaluser

Host local
    HostName 10.9.0.1
    User boxuser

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

Host -bad-option-alias
    HostName 1.2.3.4

Host *
    Port 2222
"""
let topo = SSHConfigParser.parse(configText: cfg)
expect(topo.nodes.map(\.id) == [SSHNode.localNodeID, "local", "company", "cloud-dev", "gpu-inner", "legacy-box"], "node list mismatch: \(topo.nodes.map(\.id))")
expect(topo.node(id: SSHNode.localNodeID)?.isLocal == true, "built-in This Mac isolated from Host local")
expect(topo.node(id: "local")?.isLocal == false, "Host local stays remote")
expect(topo.node(id: "company")?.user == "globaluser", "pre-Host global default wins first-match-wins like OpenSSH")
expect(topo.node(id: "gpu-inner")?.port == 2222, "wildcard port fallback")
let edges = Set(topo.staticEdges.map(\.id))
expect(edges.contains("\(SSHNode.localNodeID)->company"), "edge local->company")
expect(edges.contains("company->cloud-dev"), "edge company->cloud-dev")
expect(edges.contains("cloud-dev->gpu-inner"), "edge cloud-dev->gpu-inner")
expect(edges.contains("company->legacy-box"), "edge company->legacy-box")

// 2. Target-correlated allocated port parsing
let multiErr = """
Allocated port 30001 for remote forward to 127.0.0.1:8080
Allocated port 43891 for remote forward to /tmp/rt-501/b-1234.sock
"""
expect(RelayErrorClassifier.parseAllocatedRemotePort(from: multiErr, expectedTarget: "/tmp/rt-501/b-1234.sock") == 43891, "exact target port")
expect(RelayErrorClassifier.parseAllocatedRemotePort(from: multiErr, expectedTarget: "127.0.0.1:22") == nil, "mismatch target returns nil")

// 3. Error classifier skips Warning lines
let errOut = "Warning: Permanently added host\nPermission denied (publickey).\n"
expect(RelayErrorClassifier.classify(stderr: errOut).contains("ssh-agent"), "auth err")

// 4. Private 0700 Unix bridge socket path & cleanup
let sockPath = try LocalSocketHelper.makeBridgeSocketPath(linkId: "abcdef1234567890")
expect(sockPath.count < 100 && sockPath.hasSuffix(".sock"), "short darwin unix socket path")
LocalSocketHelper.removeSocket(at: sockPath)

// 5. Relay command only exposed when active + safe shell quoting + failed link hides commands
let activeLink = RelayLink(
    consumerId: "cloud-dev",
    consumerName: "cloud-dev",
    providerId: "company",
    providerName: "company",
    providerUser: "rufeng",
    requestedTTL: .hour1,
    remotePort: 51234,
    expiresAt: Date().addingTimeInterval(1800),
    state: .active
)
expect(activeLink.sshCommand == "ssh -p 51234 rufeng@127.0.0.1", "active ssh command")
var failedLink = activeLink
failedLink.state = .failed("disconnected")
expect(failedLink.sshCommand == nil && failedLink.scpCommand == nil, "failed link suppresses copyable commands")

// 6. SemVer & SHA256SUMS parsing for Auto-Updater
expect(SemVer("v0.2.0")! > SemVer("0.1.0")!, "semver compare")
expect(SemVer("v0.1.0")! == SemVer("0.1.0")!, "semver equality")
let sumTxt = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  Retunnel-macos-arm64.zip\n"
expect(
    UpdateManager.extractChecksum(for: "Retunnel-macos-arm64.zip", from: sumTxt)
        == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "sha256 extraction"
)

print("ALL 6 RETUNNEL CORE TESTS PASSED!")
SWIFT

"$TEST_BIN"
