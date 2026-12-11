import Foundation

public enum NodeAccessMode: Equatable, Hashable, Sendable {
    case nativeConfig
    case activatedProxyJump(viaAlias: String, persisted: Bool)
    case activatedJumpCredential(viaAlias: String)

    public var isActivatedGhost: Bool {
        switch self {
        case .nativeConfig: return false
        case .activatedProxyJump, .activatedJumpCredential: return true
        }
    }

    public var shortBadge: String? {
        switch self {
        case .nativeConfig: return nil
        case .activatedProxyJump(_, let persisted):
            return persisted ? L10n.tr("已同步", "Synced") : L10n.tr("借道", "Relay")
        case .activatedJumpCredential:
            return L10n.tr("跳板凭证", "Jump Key")
        }
    }
}

public struct SSHNode: Identifiable, Hashable, Sendable {
    public static let localNodeID = "__retunnel_local__"

    public let id: String
    public let alias: String
    public let displayName: String
    public let hostName: String?
    public let user: String?
    public let port: Int
    public let proxyJumpChain: [String]
    public let isLocal: Bool
    public let accessMode: NodeAccessMode

    public init(
        id: String,
        alias: String,
        displayName: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int = 22,
        proxyJumpChain: [String] = [],
        isLocal: Bool = false,
        accessMode: NodeAccessMode = .nativeConfig
    ) {
        self.id = id
        self.alias = alias
        self.displayName = displayName
        self.hostName = hostName
        self.user = user
        self.port = port
        self.proxyJumpChain = proxyJumpChain
        self.isLocal = isLocal
        self.accessMode = accessMode
    }

    public static func local(user: String = NSUserName()) -> SSHNode {
        SSHNode(
            id: localNodeID,
            alias: localNodeID,
            displayName: "This Mac",
            hostName: "127.0.0.1",
            user: user,
            port: 22,
            proxyJumpChain: [],
            isLocal: true
        )
    }

    public var effectiveUser: String {
        if let u = user?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            return u
        }
        return NSUserName()
    }

    public var subtitle: String {
        if isLocal { return "\(effectiveUser)@localhost" }
        var parts: [String] = []
        if let h = hostName, !h.isEmpty, h != alias {
            parts.append(h)
        }
        if port != 22 {
            parts.append(":\(port)")
        }
        if parts.isEmpty, let u = user, !u.isEmpty {
            return u
        }
        return parts.joined(separator: " ")
    }
}

public struct SSHStaticEdge: Identifiable, Hashable, Sendable {
    public let from: String
    public let to: String

    public var id: String { "\(from)->\(to)" }

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public struct SSHTopology: Sendable, Equatable {
    public let nodes: [SSHNode]
    public let staticEdges: [SSHStaticEdge]

    public init(nodes: [SSHNode], staticEdges: [SSHStaticEdge]) {
        self.nodes = nodes
        self.staticEdges = staticEdges
    }

    public func node(id: String) -> SSHNode? {
        nodes.first(where: { $0.id == id })
    }
}

public struct DiscoveredGhostHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let viaNodeId: String
    public let viaAlias: String
    public let viaDisplayName: String
    public let alias: String
    public let hostName: String?
    public let user: String?
    public let port: Int

    public init(
        viaNodeId: String,
        viaAlias: String,
        viaDisplayName: String,
        alias: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int = 22
    ) {
        self.id = "ghost::\(viaNodeId)::\(alias)"
        self.viaNodeId = viaNodeId
        self.viaAlias = viaAlias
        self.viaDisplayName = viaDisplayName
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
    }

    public var targetHost: String {
        if let h = hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            return h
        }
        return alias
    }

    public var subtitle: String {
        var parts: [String] = []
        if let h = hostName, !h.isEmpty, h != alias {
            parts.append(h)
        }
        if port != 22 {
            parts.append(":\(port)")
        }
        if parts.isEmpty, let u = user, !u.isEmpty {
            return u
        }
        return parts.joined(separator: " ")
    }
}

public enum GhostActivationState: Equatable, Sendable {
    case idle
    case activating
    case failed(String)
}

public enum RelayTTL: Int, CaseIterable, Identifiable, Sendable {
    case min15 = 900
    case min30 = 1800
    case hour1 = 3600
    case hour2 = 7200

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .min15: return "15m"
        case .min30: return "30m"
        case .hour1: return "1h"
        case .hour2: return "2h"
        }
    }

    public var seconds: TimeInterval { TimeInterval(rawValue) }
}

public enum RelayState: Equatable, Sendable {
    case connecting(stage: String)
    case active
    case stopping
    case failed(String)

    public var isLive: Bool {
        switch self {
        case .connecting, .active: return true
        case .stopping, .failed: return false
        }
    }
}

public enum NodeProbeState: Equatable, Sendable {
    case unknown
    case probing
    case reachable(rttMs: Int)
    case unreachable(String)
}

public enum RelayVerificationState: Equatable, Sendable {
    case idle
    case verifying
    case verified(rttMs: Int)
    case failed(String)
}

public struct RelayLink: Identifiable, Equatable, Sendable {
    public let id: String
    /// Machine where the temporary reverse loopback port is opened (wants to SSH back).
    public let consumerId: String
    public let consumerName: String
    /// Target machine whose SSHD is being exposed back to consumer.
    public let providerId: String
    public let providerName: String
    public let providerUser: String
    public let providerPort: Int
    public let requestedTTL: RelayTTL
    public var routePath: [String]
    public var remotePort: Int?
    public var localBridgeSocket: String?
    public var remoteAgentSocket: String?
    public var agentMode: AgentRelayMode?
    public var verificationState: RelayVerificationState
    public let createdAt: Date
    public var expiresAt: Date
    public var deadline: ContinuousClock.Instant
    public var state: RelayState

    public init(
        id: String = UUID().uuidString.lowercased(),
        consumerId: String,
        consumerName: String,
        providerId: String,
        providerName: String,
        providerUser: String,
        providerPort: Int = 22,
        requestedTTL: RelayTTL = .min30,
        routePath: [String] = [],
        remotePort: Int? = nil,
        localBridgeSocket: String? = nil,
        remoteAgentSocket: String? = nil,
        agentMode: AgentRelayMode? = nil,
        verificationState: RelayVerificationState = .idle,
        createdAt: Date = Date(),
        expiresAt: Date,
        deadline: ContinuousClock.Instant? = nil,
        state: RelayState = .connecting(stage: L10n.tr("正在建立反向隧道…", "Establishing reverse tunnel…"))
    ) {
        self.id = id
        self.consumerId = consumerId
        self.consumerName = consumerName
        self.providerId = providerId
        self.providerName = providerName
        self.providerUser = providerUser
        self.providerPort = providerPort
        self.requestedTTL = requestedTTL
        self.routePath = routePath
        self.remotePort = remotePort
        self.localBridgeSocket = localBridgeSocket
        self.remoteAgentSocket = remoteAgentSocket
        self.agentMode = agentMode
        self.verificationState = verificationState
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        let dur = max(0, expiresAt.timeIntervalSince(createdAt))
        self.deadline = deadline ?? ContinuousClock.now.advanced(by: .seconds(dur))
        self.state = state
    }

    private static func isSafeSSHUser(_ u: String) -> Bool {
        !u.isEmpty && u.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var agentEnvPrefix: String {
        guard let sock = remoteAgentSocket, !sock.isEmpty else { return "" }
        return "SSH_AUTH_SOCK=\(sock) "
    }

    /// Only expose copyable commands while the relay is actively up.
    /// Uses `-o NoHostAuthenticationForLocalhost=yes` to avoid transient port known_hosts clutter & yes/no prompts.
    public var sshCommand: String? {
        guard state == .active, let port = remotePort, port > 0 else { return nil }
        let base = "\(agentEnvPrefix)ssh -o NoHostAuthenticationForLocalhost=yes -p \(port)"
        if Self.isSafeSSHUser(providerUser) {
            return "\(base) \(providerUser)@127.0.0.1"
        }
        return "\(base) -l \(Self.shellQuote(providerUser)) 127.0.0.1"
    }

    public var scpCommand: String? {
        guard state == .active, let port = remotePort, port > 0 else { return nil }
        let base = "\(agentEnvPrefix)scp -o NoHostAuthenticationForLocalhost=yes -P \(port)"
        if Self.isSafeSSHUser(providerUser) {
            return "\(base) \(providerUser)@127.0.0.1:/path/to/file ."
        }
        return "\(base) -o User=\(Self.shellQuote(providerUser)) 127.0.0.1:/path/to/file ."
    }

    public var rsyncCommand: String? {
        guard state == .active, let port = remotePort, port > 0 else { return nil }
        let sshTransport = "ssh -o NoHostAuthenticationForLocalhost=yes -p \(port)"
        if Self.isSafeSSHUser(providerUser) {
            return "\(agentEnvPrefix)rsync -avz -e \"\(sshTransport)\" ./ \(providerUser)@127.0.0.1:/path/to/dest/"
        }
        return "\(agentEnvPrefix)rsync -avz -e \"\(sshTransport) -l \(Self.shellQuote(providerUser))\" ./ 127.0.0.1:/path/to/dest/"
    }

    public func remainingSeconds(at now: ContinuousClock.Instant = .now) -> Int {
        let diff = now.duration(to: deadline)
        let sec = Double(diff.components.seconds) + Double(diff.components.attoseconds) / 1e18
        return max(0, Int(sec.rounded(.down)))
    }

    public func formattedRemaining(at now: ContinuousClock.Instant = .now) -> String {
        let sec = remainingSeconds(at: now)
        if sec <= 0 { return "0s" }
        let mins = sec / 60
        let remSec = sec % 60
        if mins >= 60 {
            let h = mins / 60
            let rm = mins % 60
            return rm > 0 ? "\(h)h\(rm)m" : "\(h)h"
        }
        if mins >= 5 {
            return "\(mins)m"
        }
        return String(format: "%d:%02d", mins, remSec)
    }

    public func isLowTTL(at now: ContinuousClock.Instant = .now) -> Bool {
        remainingSeconds(at: now) <= 120
    }
}
