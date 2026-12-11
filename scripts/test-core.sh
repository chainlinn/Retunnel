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
import Darwin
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

// 5. Relay command only exposed when active + NoHostAuthenticationForLocalhost + optional scoped agent socket
let activeLink = RelayLink(
    consumerId: "cloud-dev",
    consumerName: "cloud-dev",
    providerId: "company",
    providerName: "company",
    providerUser: "rufeng",
    requestedTTL: .hour1,
    remotePort: 51234,
    remoteAgentSocket: "/tmp/rt-a-deadbeef.sock",
    agentMode: .scopedKey(count: 1),
    expiresAt: Date().addingTimeInterval(1800),
    state: .active
)
expect(
    activeLink.sshCommand == "SSH_AUTH_SOCK=/tmp/rt-a-deadbeef.sock ssh -o NoHostAuthenticationForLocalhost=yes -p 51234 rufeng@127.0.0.1",
    "active ssh command with scoped agent: \(activeLink.sshCommand ?? "nil")"
)
expect(
    activeLink.scpCommand == "SSH_AUTH_SOCK=/tmp/rt-a-deadbeef.sock scp -o NoHostAuthenticationForLocalhost=yes -P 51234 rufeng@127.0.0.1:/path/to/file .",
    "active scp command with scoped agent"
)
var fallbackLink = activeLink
fallbackLink.remoteAgentSocket = nil
expect(
    fallbackLink.sshCommand == "ssh -o NoHostAuthenticationForLocalhost=yes -p 51234 rufeng@127.0.0.1",
    "fallback ssh command without agent"
)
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

// 7. ScopedSSHAgentProxy wire encoding, public key blob parsing & live read-only single-key filtering
let k1 = Data("ssh-ed25519-allowed-key-blob-0001".utf8)
let k2 = Data("ssh-ed25519-secret-other-key-0002".utf8)
let encoded = ScopedSSHAgentProxy.encodeIdentitiesAnswer([(k1, Data("work".utf8)), (k2, Data("prod".utf8))])
let decoded = ScopedSSHAgentProxy.parseIdentitiesAnswer(encoded)
expect(decoded?.count == 2 && decoded?[0].blob == k1 && decoded?[1].blob == k2, "agent identities round-trip")

let pubText = "ssh-ed25519 \(k1.base64EncodedString()) user@mac\n"
let parsedBlobs = ScopedSSHAgentProxy.parseOpenSSHPublicKeyBlob(fromText: pubText)
expect(parsedBlobs == [k1], "openssh pubkey base64 parse")

// Live mock upstream Unix socket agent test
let mockDir = "/tmp/rt-agent-test-\(getpid())"
try FileManager.default.createDirectory(atPath: mockDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: mockDir) }
let mockUpSock = "\(mockDir)/up.sock"
let proxySock = "\(mockDir)/proxy.sock"

func runMockUpstream(path: String, ready: DispatchSemaphore) {
    unlink(path)
    let lfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let b = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, v) in b.enumerated() { buf[i] = v }
        buf[b.count] = 0
    }
    let brc = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard brc == 0 else {
        fputs("mock bind failed errno=\(errno)\n", stderr)
        ready.signal()
        return
    }
    _ = Darwin.listen(lfd, 8)
    ready.signal()
    for _ in 0..<8 {
        let cfd = Darwin.accept(lfd, nil, nil)
        if cfd < 0 { break }
        while true {
            var hdr = [UInt8](repeating: 0, count: 4)
            if Darwin.read(cfd, &hdr, 4) != 4 { break }
            let len = (Int(hdr[0]) << 24) | (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            var body = [UInt8](repeating: 0, count: len)
            if Darwin.read(cfd, &body, len) != len { break }
            let reply: Data
            if body[0] == 11 {
                reply = ScopedSSHAgentProxy.encodeIdentitiesAnswer([(k1, Data("work".utf8)), (k2, Data("prod".utf8))])
            } else if body[0] == 13 {
                reply = Data([14, 0, 0, 0, 4, 0xde, 0xad, 0xbe, 0xef])
            } else {
                reply = Data([5])
            }
            var rlen = UInt32(reply.count).bigEndian
            _ = withUnsafeBytes(of: &rlen) { Darwin.write(cfd, $0.baseAddress!, 4) }
            _ = reply.withUnsafeBytes { Darwin.write(cfd, $0.baseAddress!, reply.count) }
        }
        Darwin.close(cfd)
    }
    Darwin.close(lfd)
}

let upReady = DispatchSemaphore(value: 0)
DispatchQueue.global().async { runMockUpstream(path: mockUpSock, ready: upReady) }
expect(upReady.wait(timeout: .now() + 2) == .success, "mock upstream started")

let proxy = ScopedSSHAgentProxy(
    localSocketPath: proxySock,
    upstreamSocketPath: mockUpSock,
    allowedKeyBlobs: Set([k1]),
    mode: .scopedKey(count: 1)
)
try proxy.start()
usleep(80_000)

// 7a. REQUEST_IDENTITIES returns ONLY k1 (k2 hidden!)
let visibleBlobs = ScopedSSHAgentProxy.queryUpstreamKeyBlobs(socketPath: proxySock)
expect(visibleBlobs == [k1], "scoped proxy must expose ONLY allowed key k1, got \(visibleBlobs?.count ?? -1)")

// 7b. Helper to send arbitrary frame to proxySock
func sendAgentFrame(_ payload: Data) -> Data? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    defer { Darwin.close(fd) }
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let b = Array(proxySock.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, v) in b.enumerated() { buf[i] = v }
        buf[b.count] = 0
    }
    let rc = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard rc == 0 else { return nil }
    var len = UInt32(payload.count).bigEndian
    _ = withUnsafeBytes(of: &len) { Darwin.write(fd, $0.baseAddress!, 4) }
    _ = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, payload.count) }
    var hdr = [UInt8](repeating: 0, count: 4)
    guard Darwin.read(fd, &hdr, 4) == 4 else { return nil }
    let rlen = (Int(hdr[0]) << 24) | (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
    var body = Data(count: rlen)
    let got = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, rlen) }
    return got == rlen ? body : nil
}

func makeSignReq(blob: Data) -> Data {
    var d = Data([13])
    var bl = UInt32(blob.count).bigEndian
    withUnsafeBytes(of: &bl) { d.append(contentsOf: $0) }
    d.append(blob)
    var dl = UInt32(4).bigEndian
    withUnsafeBytes(of: &dl) { d.append(contentsOf: $0) }
    d.append(contentsOf: [1, 2, 3, 4])
    d.append(contentsOf: [0, 0, 0, 0])
    return d
}

// Allowed key sign succeeds (14), disallowed key sign rejected (5), mutating ADD_IDENTITY (17) rejected (5)!
expect(sendAgentFrame(makeSignReq(blob: k1))?.first == 14, "allowed key sign succeeds")
expect(sendAgentFrame(makeSignReq(blob: k2))?.first == 5, "disallowed key sign rejected")
expect(sendAgentFrame(Data([17, 0, 0, 0, 0]))?.first == 5, "mutating opcode strictly rejected")
proxy.stop()

// 8. Outer Ghost Host Discovery (including CRLF resilience) & Reversible retunnel.conf Sync
let remoteCfg = "Host gpu-inner\r\n    HostName 10.0.8.9\r\n    User ai\r\n    Port 2222\r\n\r\nHost company\n    HostName 100.124.65.70\n\nHost local-loop\n    HostName 127.0.0.1\n\nHost *\n    ServerAliveInterval 30\n"
let viaCompany = topo.node(id: "company")!
let ghosts = RemoteHostDiscovery.parseDiscoveredHosts(
    configText: remoteCfg,
    viaNode: viaCompany,
    existingNodes: [SSHNode.local(), viaCompany]
)
expect(ghosts.count == 1 && ghosts[0].alias == "gpu-inner" && ghosts[0].port == 2222 && ghosts[0].user == "ai", "ghost discovery filtering & CRLF strip: \(ghosts)")

let syncDir = URL(fileURLWithPath: "/tmp/rt-sync-test-\(getpid())", isDirectory: true)
try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: syncDir) }
let mainCfgURL = syncDir.appendingPathComponent("config")
let managedCfgURL = syncDir.appendingPathComponent("retunnel.conf")
try "Host existing\n    HostName 1.2.3.4\n".write(to: mainCfgURL, atomically: true, encoding: .utf8)

try RetunnelSSHConfigSync.upsertManagedHost(
    alias: "gpu-inner",
    hostName: "10.0.8.9",
    user: "ai",
    port: 2222,
    proxyJump: "company",
    mainConfigURL: mainCfgURL,
    managedURL: managedCfgURL
)
let mainAfter = try String(contentsOf: mainCfgURL, encoding: .utf8)
let managedAfter = try String(contentsOf: managedCfgURL, encoding: .utf8)
expect(mainAfter.contains("Include ~/.ssh/retunnel.conf") && mainAfter.contains("Host existing"), "main config preserves user entries and adds Include")
expect(managedAfter.contains("Host gpu-inner") && managedAfter.contains("ProxyJump company"), "managed retunnel.conf contains host")

try RetunnelSSHConfigSync.removeManagedHost(alias: "gpu-inner", managedURL: managedCfgURL)
let managedRemoved = try String(contentsOf: managedCfgURL, encoding: .utf8)
expect(!managedRemoved.contains("Host gpu-inner"), "managed host cleanly removed on deactivate")

// 9. Pure-SSH HostIdentity (SSHD fingerprint Core ID), known_hosts parsing, & probe output parsing
let samplePubKeyA = "ssh-ed25519 \(Data("mock-openssh-ed25519-key-alpha-01".utf8).base64EncodedString()) santu@alpha"
let samplePubKeyB = "ssh-ed25519 \(Data("mock-openssh-ed25519-key-beta-002".utf8).base64EncodedString()) santu@beta"
let fpA = SSHHostKeyHelper.fingerprintSHA256(fromOpenSSHPublicKeyLine: samplePubKeyA)
let fpB = SSHHostKeyHelper.fingerprintSHA256(fromOpenSSHPublicKeyLine: samplePubKeyB)
expect(fpA != nil && fpA!.hasPrefix("SHA256:") && fpA != fpB, "deterministic distinct SHA256 fingerprints")

let knownHostsText = """
# comment
100.123.104.8 \(samplePubKeyA)
[10.0.8.9]:2222 \(samplePubKeyB)
|1|hashed|entry \(samplePubKeyB)
"""
let parsedKH = SSHHostKeyHelper.parseKnownHosts(knownHostsText)
expect(parsedKH["100.123.104.8:22"]?.contains(fpA!) == true, "known_hosts default port 22 lookup")
expect(parsedKH["10.0.8.9:2222"]?.contains(fpB!) == true, "known_hosts custom [host]:port lookup")

let probeOut = "RTID:mac-mini\nRTPUB:\(samplePubKeyA)\n"
let probeParsed = SSHHostKeyHelper.parseProbeIdentityOutput(probeOut)
expect(probeParsed.hostname == "mac-mini" && probeParsed.fingerprints == Set([fpA!]), "probe identity output parsing")

let id1 = HostIdentity(canonicalHost: "100.115.131.126", port: 22, hostKeyFingerprints: [fpB!])
let id2 = HostIdentity(canonicalHost: "pve.internal.lan", port: 22, hostKeyFingerprints: [fpB!])
expect(id1.matchesPhysically(id2), "same SSHD host key matches across different hostnames/aliases")

// 10. Real 1st-hop direct discovery: filters ProxyJump cascades, This Mac self-loops, and physical duplicates!
let fakeLocalId = LocalMachineIdentity(
    hostKeyFingerprints: [fpA!],
    localAddresses: ["100.123.104.8", "192.168.1.50"],
    localHostnames: ["santudemac-mini.local", "santudemac-mini"]
)
let existingPve = SSHNode(id: "pve", alias: "pve", displayName: "pve", hostName: "100.115.131.126", port: 22)
let noisyRemoteCfg = """
Host home
    HostName 100.123.104.8
    User santu

Host home-pve-alias
    HostName 100.115.131.126
    User root

Host relayed-bohrium
    HostName 39.98.88.5
    ProxyJump home

Host fnos
    HostName 10.0.0.99
    User admin
"""
let outcome = RemoteHostDiscovery.discover(
    configText: noisyRemoteCfg,
    viaNode: viaCompany,
    existingNodes: [SSHNode.local(), viaCompany, existingPve],
    identities: ["pve": id1],
    localIdentity: fakeLocalId,
    remoteKnownHosts: parsedKH
)
expect(outcome.hosts.map(\.alias) == ["fnos"], "ONLY real 1st-hop direct neighbor fnos survives: \(outcome.hosts.map(\.alias))")
expect(outcome.filteredSelfCount == 1, "home self-loop filtered (\(outcome.filteredSelfCount))")
expect(outcome.filteredDuplicateCount == 1, "home-pve-alias physical duplicate filtered (\(outcome.filteredDuplicateCount))")
expect(outcome.filteredMultiHopCount == 1, "relayed-bohrium ProxyJump entry filtered (\(outcome.filteredMultiHopCount))")

// 11. TopologyGraph route planning, Star-of-Stars non-overlap layout, and upstream+downstream hover illumination
let plan = TopologyGraph.planRelayRoute(topology: topo, consumerId: "cloud-dev", providerId: "local")
expect(plan?.fullPathLabels == ["cloud-dev", "company", "This Mac", "local"] && plan?.hopCount == 3 && plan?.isLongPath == true, "3-hop route plan: \(String(describing: plan))")

let layout = TopologyGraph.buildStarOfStarsLayout(
    topology: topo,
    ghosts: outcome.hosts,
    in: CGSize(width: 980, height: 640)
)
expect(layout.nodes.count == topo.nodes.count + outcome.hosts.count, "layout contains all solid + ghost nodes")
let litForCloudDev = TopologyGraph.illuminatedEdgeIds(in: layout, focalId: "cloud-dev")
expect(litForCloudDev.contains("\(SSHNode.localNodeID)->company") && litForCloudDev.contains("company->cloud-dev"), "hovering Ring-2 node illuminates full upstream chain to This Mac: \(litForCloudDev)")
expect(litForCloudDev.contains("cloud-dev->gpu-inner"), "hovering Ring-2 node also illuminates its downstream child")

// 12. RelayLink rsyncCommand generation
expect(activeLink.rsyncCommand?.contains("rsync -avz") == true && activeLink.rsyncCommand?.contains("-p 51234") == true, "rsyncCommand generated for active link")

// 13. Bilingual Localization switching (zh-Hans <-> en) & system locale detection
let savedLangPref = LocalizationStore.shared.preference
defer { LocalizationStore.shared.setLanguage(savedLangPref) }
LocalizationStore.shared.setLanguage(.en)
expect(L10n.isEnglish && L10n.tr("中文", "English") == "English", "English mode localization")
expect(RelayErrorClassifier.classify(stderr: errOut).contains("ssh-agent"), "English error classifier preserves ssh-agent guidance")
LocalizationStore.shared.setLanguage(.zhHans)
expect(!L10n.isEnglish && L10n.tr("中文", "English") == "中文", "Chinese mode localization")
expect(AppLanguage.system.resolvedIsEnglish(preferredLanguages: ["en-US"]) == true, "System defaults to English for en-US")
expect(AppLanguage.system.resolvedIsEnglish(preferredLanguages: ["zh-Hans-CN"]) == false, "System defaults to Chinese for zh-Hans")

print("ALL 13 RETUNNEL CORE TESTS PASSED!")
SWIFT

"$TEST_BIN"
