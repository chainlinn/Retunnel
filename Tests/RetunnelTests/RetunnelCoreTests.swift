import XCTest
@testable import RetunnelCore

final class RetunnelCoreTests: XCTestCase {
    func testSSHConfigParsingMultiHopAndNamespaceIsolation() {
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

        Host *
            Port 2222
        """

        let topo = SSHConfigParser.parse(configText: cfg)
        XCTAssertEqual(topo.nodes.map(\.id), [SSHNode.localNodeID, "local", "company", "cloud-dev", "gpu-inner", "legacy-box"])
        XCTAssertEqual(topo.node(id: SSHNode.localNodeID)?.isLocal, true)
        XCTAssertEqual(topo.node(id: "local")?.isLocal, false)
        XCTAssertEqual(topo.node(id: "company")?.user, "globaluser")
        XCTAssertEqual(topo.node(id: "gpu-inner")?.port, 2222)

        let edgeIds = Set(topo.staticEdges.map(\.id))
        XCTAssertTrue(edgeIds.contains("\(SSHNode.localNodeID)->company"))
        XCTAssertTrue(edgeIds.contains("company->cloud-dev"))
        XCTAssertTrue(edgeIds.contains("cloud-dev->gpu-inner"))
        XCTAssertTrue(edgeIds.contains("company->legacy-box"))
    }

    func testAllocatedPortTargetCorrelation() {
        let stderr = """
        Allocated port 30001 for remote forward to 127.0.0.1:8080
        Allocated port 43891 for remote forward to /tmp/rt-501/b-1234.sock
        """
        XCTAssertEqual(RelayErrorClassifier.parseAllocatedRemotePort(from: stderr, expectedTarget: "/tmp/rt-501/b-1234.sock"), 43891)
        XCTAssertNil(RelayErrorClassifier.parseAllocatedRemotePort(from: stderr, expectedTarget: "127.0.0.1:22"))
    }

    func testRelayCommandsAndSuppressionWhenFailed() {
        var link = RelayLink(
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
        XCTAssertEqual(link.sshCommand, "ssh -o NoHostAuthenticationForLocalhost=yes -p 51234 rufeng@127.0.0.1")
        XCTAssertTrue(link.rsyncCommand?.contains("rsync -avz") == true)
        link.state = .failed("disconnected")
        XCTAssertNil(link.sshCommand)
        XCTAssertNil(link.scpCommand)
        XCTAssertNil(link.rsyncCommand)
    }

    func testHostIdentityAndRealFirstHopDiscoveryFiltering() {
        let pubA = "ssh-ed25519 \(Data("mock-openssh-ed25519-key-alpha-01".utf8).base64EncodedString()) santu@alpha"
        let fpA = SSHHostKeyHelper.fingerprintSHA256(fromOpenSSHPublicKeyLine: pubA)
        XCTAssertNotNil(fpA)

        let localId = LocalMachineIdentity(
            hostKeyFingerprints: [fpA!],
            localAddresses: ["100.123.104.8"],
            localHostnames: ["mac-mini"]
        )
        let viaCompany = SSHNode(id: "company", alias: "company", displayName: "company", hostName: "100.124.65.70")
        let pve = SSHNode(id: "pve", alias: "pve", displayName: "pve", hostName: "100.115.131.126")
        let cfg = """
        Host home
            HostName 100.123.104.8
        Host pve-dup
            HostName 100.115.131.126
        Host two-hop
            HostName 39.98.88.5
            ProxyJump home
        Host fnos
            HostName 10.0.0.99
        """
        let outcome = RemoteHostDiscovery.discover(
            configText: cfg,
            viaNode: viaCompany,
            existingNodes: [SSHNode.local(), viaCompany, pve],
            localIdentity: localId
        )
        XCTAssertEqual(outcome.hosts.map(\.alias), ["fnos"])
        XCTAssertEqual(outcome.filteredSelfCount, 1)
        XCTAssertEqual(outcome.filteredDuplicateCount, 1)
        XCTAssertEqual(outcome.filteredMultiHopCount, 1)
    }

    func testSemVerAndChecksumExtraction() {
        XCTAssertGreaterThan(SemVer("v0.2.0")!, SemVer("0.1.0")!)
        let txt = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  Retunnel-macos-arm64.zip\n"
        XCTAssertEqual(
            UpdateManager.extractChecksum(for: "Retunnel-macos-arm64.zip", from: txt),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
    }

    func testBilingualLocalizationResolution() {
        XCTAssertTrue(AppLanguage.system.resolvedIsEnglish(preferredLanguages: ["en-US"]))
        XCTAssertFalse(AppLanguage.system.resolvedIsEnglish(preferredLanguages: ["zh-Hans-CN"]))
        let prev = LocalizationStore.shared.preference
        defer { LocalizationStore.shared.setLanguage(prev) }
        LocalizationStore.shared.setLanguage(.en)
        XCTAssertEqual(L10n.tr("中文", "English"), "English")
        LocalizationStore.shared.setLanguage(.zhHans)
        XCTAssertEqual(L10n.tr("中文", "English"), "中文")
    }
}
