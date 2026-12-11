import XCTest
@testable import BackhopCore

final class BackhopCoreTests: XCTestCase {
    func testSSHConfigParsingMultiHopAndWildcards() {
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

        # Global fallback defaults (OpenSSH first-match-wins)
        Host *
            User devops
            Port 2222
        """

        let topo = SSHConfigParser.parse(configText: cfg)
        XCTAssertEqual(topo.nodes.map(\.id), ["local", "company", "cloud-dev", "gpu-inner", "legacy-box"])

        let company = topo.node(id: "company")
        XCTAssertEqual(company?.user, "rufeng")
        XCTAssertEqual(company?.port, 22)

        let gpu = topo.node(id: "gpu-inner")
        XCTAssertEqual(gpu?.user, "devops") // inherited from Host *
        XCTAssertEqual(gpu?.port, 2222)     // inherited from Host *
        XCTAssertEqual(gpu?.proxyJumpChain, ["company", "cloud-dev"])

        let edgeIds = Set(topo.staticEdges.map(\.id))
        XCTAssertTrue(edgeIds.contains("local->company"))
        XCTAssertTrue(edgeIds.contains("company->cloud-dev"))
        XCTAssertTrue(edgeIds.contains("cloud-dev->gpu-inner"))
        XCTAssertTrue(edgeIds.contains("company->legacy-box"))
    }

    func testAllocatedPortRegexParsing() {
        let stderr = """
        Warning: Permanently added '10.0.0.2' (ED25519) to the list of known hosts.
        Allocated port 43891 for remote forward to 127.0.0.1:22
        """
        XCTAssertEqual(RelayErrorClassifier.parseAllocatedRemotePort(from: stderr), 43891)
        XCTAssertNil(RelayErrorClassifier.parseAllocatedRemotePort(from: "Error: remote port forwarding failed"))
    }

    func testSSHErrorClassification() {
        XCTAssertTrue(
            RelayErrorClassifier.classify(stderr: "Error: remote port forwarding failed for listen port 0")
                .contains("AllowTcpForwarding")
        )
        XCTAssertTrue(
            RelayErrorClassifier.classify(stderr: "Permission denied (publickey).")
                .contains("ssh-agent")
        )
    }

    func testLoopbackPortAllocation() throws {
        let port = try LoopbackPortHelper.allocateFreeLoopbackPort()
        XCTAssertGreaterThan(port, 1024)
        XCTAssertLessThanOrEqual(port, 65535)
    }

    func testRelayCommandFormattingAndTTL() {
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
        XCTAssertEqual(link.sshCommand, "ssh -p 51234 rufeng@127.0.0.1")
        XCTAssertEqual(link.scpCommand, "scp -P 51234 rufeng@127.0.0.1:/path/to/file .")
        XCTAssertEqual(link.formattedRemaining(at: now), "30m")
        XCTAssertFalse(link.isLowTTL(at: now))
        XCTAssertTrue(link.isLowTTL(at: now.addingTimeInterval(1700)))
    }
}
