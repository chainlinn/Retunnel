import Foundation

public struct SSHNode: Identifiable, Hashable, Sendable {
    public let id: String
    public let alias: String
    public let displayName: String
    public let hostName: String?
    public let user: String?
    public let port: Int
    public let proxyJumpChain: [String]
    public let isLocal: Bool

    public init(
        id: String,
        alias: String,
        displayName: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int = 22,
        proxyJumpChain: [String] = [],
        isLocal: Bool = false
    ) {
        self.id = id
        self.alias = alias
        self.displayName = displayName
        self.hostName = hostName
        self.user = user
        self.port = port
        self.proxyJumpChain = proxyJumpChain
        self.isLocal = isLocal
    }

    public static func local(user: String = NSUserName()) -> SSHNode {
        SSHNode(
            id: "local",
            alias: "local",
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
    public var remotePort: Int?
    public var localBridgePort: Int?
    public let createdAt: Date
    public var expiresAt: Date
    public var state: RelayState

    public init(
        id: String = UUID().uuidString.prefix(8).lowercased(),
        consumerId: String,
        consumerName: String,
        providerId: String,
        providerName: String,
        providerUser: String,
        providerPort: Int = 22,
        remotePort: Int? = nil,
        localBridgePort: Int? = nil,
        createdAt: Date = Date(),
        expiresAt: Date,
        state: RelayState = .connecting(stage: "正在建立反向隧道…")
    ) {
        self.id = id
        self.consumerId = consumerId
        self.consumerName = consumerName
        self.providerId = providerId
        self.providerName = providerName
        self.providerUser = providerUser
        self.providerPort = providerPort
        self.remotePort = remotePort
        self.localBridgePort = localBridgePort
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.state = state
    }

    public var sshCommand: String? {
        guard let port = remotePort, port > 0 else { return nil }
        return "ssh -p \(port) \(providerUser)@127.0.0.1"
    }

    public var scpCommand: String? {
        guard let port = remotePort, port > 0 else { return nil }
        return "scp -P \(port) \(providerUser)@127.0.0.1:/path/to/file ."
    }

    public func remainingSeconds(at now: Date = Date()) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now).rounded(.down)))
    }

    public func formattedRemaining(at now: Date = Date()) -> String {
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

    public func isLowTTL(at now: Date = Date()) -> Bool {
        remainingSeconds(at: now) <= 120
    }
}
