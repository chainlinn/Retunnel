import Foundation

public struct DiscoveryOutcome: Sendable, Equatable {
    public let hosts: [DiscoveredGhostHost]
    public let filteredSelfCount: Int
    public let filteredDuplicateCount: Int
    public let filteredMultiHopCount: Int

    public var totalFilteredCount: Int {
        filteredSelfCount + filteredDuplicateCount + filteredMultiHopCount
    }

    public init(
        hosts: [DiscoveredGhostHost],
        filteredSelfCount: Int = 0,
        filteredDuplicateCount: Int = 0,
        filteredMultiHopCount: Int = 0
    ) {
        self.hosts = hosts
        self.filteredSelfCount = filteredSelfCount
        self.filteredDuplicateCount = filteredDuplicateCount
        self.filteredMultiHopCount = filteredMultiHopCount
    }
}

public enum RemoteHostDiscovery {
    private static let loopbackNames: Set<String> = [
        "localhost", "127.0.0.1", "::1", "0.0.0.0"
    ]

    /// Extracts ONLY real 1st-hop direct SSH neighbors from a remote node's `~/.ssh/config`,
    /// rejecting:
    /// 1. Multi-hop entries (`ProxyJump` / `ProxyCommand`) so 2-hop cascades never masquerade as direct links
    /// 2. Self-loops pointing back to `This Mac` (via loopback, local interface IPs, hostnames, or host-key fingerprints)
    /// 3. Physical duplicates already in `existingNodes` (by alias, canonical `host:port`, or SSH host-key fingerprint)
    public static func discover(
        configText: String,
        viaNode: SSHNode,
        existingNodes: [SSHNode],
        identities: [String: HostIdentity] = [:],
        localIdentity: LocalMachineIdentity? = nil,
        remoteKnownHosts: [String: Set<String>] = [:]
    ) -> DiscoveryOutcome {
        let parsed = SSHConfigParser.parse(configText: configText)
        let existingAliases = Set(existingNodes.map { $0.alias.lowercased() })
        let existingIds = Set(existingNodes.map { $0.id.lowercased() })

        // Build physical identities for every existing non-local node
        var existingPhysicalIdentities: [HostIdentity] = []
        for n in existingNodes where !n.isLocal {
            let base = HostIdentity(
                canonicalHost: n.hostName ?? n.alias,
                port: n.port
            )
            if let enriched = identities[n.id] {
                existingPhysicalIdentities.append(base.merged(with: enriched))
            } else {
                existingPhysicalIdentities.append(base)
            }
        }

        var results: [DiscoveredGhostHost] = []
        var seenAliases = Set<String>()
        var seenEndpoints = Set<String>()
        var filteredSelf = 0
        var filteredDuplicate = 0
        var filteredMultiHop = 0

        for node in parsed.nodes where !node.isLocal {
            let alias = node.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeToken(alias) else { continue }
            let lowerAlias = alias.lowercased()

            // Rule 1: Real 1st-hop direct SSH neighbors only (reject ProxyJump / ProxyCommand entries)
            if !node.proxyJumpChain.isEmpty {
                filteredMultiHop += 1
                continue
            }

            // Skip references to the jump host itself
            if lowerAlias == viaNode.alias.lowercased() {
                filteredDuplicate += 1
                continue
            }

            let rawTarget = (node.hostName ?? alias).trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTarget = rawTarget.lowercased()
            if loopbackNames.contains(lowerTarget) || loopbackNames.contains(lowerAlias) {
                filteredSelf += 1
                continue
            }

            // Collect any known host-key fingerprints for this candidate from the jump host's known_hosts
            var candidateFps = Set<String>()
            if let normHost = HostIdentity.normalizeHost(node.hostName ?? alias),
               let fps = remoteKnownHosts["\(normHost):\(node.port)"] {
                candidateFps.formUnion(fps)
            }
            if let fps = remoteKnownHosts["\(lowerAlias):\(node.port)"] {
                candidateFps.formUnion(fps)
            }

            // Rule 2: Reject self-loops pointing back to This Mac (even under another alias like `home`)
            if let localIdentity,
               localIdentity.matches(alias: alias, hostName: node.hostName, fingerprints: candidateFps) {
                filteredSelf += 1
                continue
            }

            // Rule 3: Deduplicate against existing nodes by alias OR physical identity (endpoint / fingerprint)
            if existingAliases.contains(lowerAlias) || existingIds.contains(lowerAlias) {
                filteredDuplicate += 1
                continue
            }

            let candidateIdentity = HostIdentity(
                canonicalHost: node.hostName ?? alias,
                port: node.port,
                hostKeyFingerprints: candidateFps
            )
            if existingPhysicalIdentities.contains(where: { $0.matchesPhysically(candidateIdentity) }) {
                filteredDuplicate += 1
                continue
            }

            guard seenAliases.insert(lowerAlias).inserted else {
                filteredDuplicate += 1
                continue
            }
            if let ep = candidateIdentity.endpointKey, !seenEndpoints.insert(ep).inserted {
                filteredDuplicate += 1
                continue
            }

            results.append(
                DiscoveredGhostHost(
                    viaNodeId: viaNode.id,
                    viaAlias: viaNode.alias,
                    viaDisplayName: viaNode.displayName,
                    alias: alias,
                    hostName: node.hostName,
                    user: node.user,
                    port: node.port
                )
            )
        }

        return DiscoveryOutcome(
            hosts: results,
            filteredSelfCount: filteredSelf,
            filteredDuplicateCount: filteredDuplicate,
            filteredMultiHopCount: filteredMultiHop
        )
    }

    /// Convenience wrapper preserving the simple array API.
    public static func parseDiscoveredHosts(
        configText: String,
        viaNode: SSHNode,
        existingNodes: [SSHNode],
        identities: [String: HostIdentity] = [:],
        localIdentity: LocalMachineIdentity? = nil,
        remoteKnownHosts: [String: Set<String>] = [:]
    ) -> [DiscoveredGhostHost] {
        discover(
            configText: configText,
            viaNode: viaNode,
            existingNodes: existingNodes,
            identities: identities,
            localIdentity: localIdentity,
            remoteKnownHosts: remoteKnownHosts
        ).hosts
    }

    public static func isSafeToken(_ token: String) -> Bool {
        guard !token.isEmpty, !token.hasPrefix("-") else { return false }
        return token.range(of: #"^[A-Za-z0-9._@:-]+$"#, options: .regularExpression) != nil
    }
}

/// Optional, clean, reversible persistence of activated relay hosts into `~/.ssh/retunnel.conf`
/// (with a single `Include ~/.ssh/retunnel.conf` directive at the top of `~/.ssh/config`).
public enum RetunnelSSHConfigSync {
    public static var managedFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("retunnel.conf")
    }

    private static let includeDirective = "Include ~/.ssh/retunnel.conf"

    public static func upsertManagedHost(
        alias: String,
        hostName: String?,
        user: String?,
        port: Int,
        proxyJump: String,
        mainConfigURL: URL = SSHConfigParser.defaultConfigURL,
        managedURL: URL = managedFileURL
    ) throws {
        guard RemoteHostDiscovery.isSafeToken(alias),
              RemoteHostDiscovery.isSafeToken(proxyJump) else {
            throw NSError(domain: "RetunnelSSHConfigSync", code: 1, userInfo: [NSLocalizedDescriptionKey: L10n.tr("主机别名包含不安全字符", "Host alias contains unsafe characters")])
        }
        if let h = hostName, !h.isEmpty, !RemoteHostDiscovery.isSafeToken(h) {
            throw NSError(domain: "RetunnelSSHConfigSync", code: 2, userInfo: [NSLocalizedDescriptionKey: L10n.tr("HostName 包含不安全字符", "HostName contains unsafe characters")])
        }
        if let u = user, !u.isEmpty, !RemoteHostDiscovery.isSafeToken(u) {
            throw NSError(domain: "RetunnelSSHConfigSync", code: 3, userInfo: [NSLocalizedDescriptionKey: L10n.tr("User 包含不安全字符", "User contains unsafe characters")])
        }

        let fm = FileManager.default
        let sshDir = managedURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: sshDir.path) {
            try fm.createDirectory(at: sshDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        var entries = parseManagedEntries(from: managedURL)
        var lines = ["Host \(alias)"]
        if let h = hostName, !h.isEmpty {
            lines.append("    HostName \(h)")
        }
        if let u = user, !u.isEmpty {
            lines.append("    User \(u)")
        }
        if port != 22 && port > 0 && port <= 65535 {
            lines.append("    Port \(port)")
        }
        lines.append("    ProxyJump \(proxyJump)")
        entries[alias] = lines.joined(separator: "\n")

        try writeManagedEntries(entries, to: managedURL)
        try ensureIncludeLine(in: mainConfigURL)
    }

    public static func removeManagedHost(
        alias: String,
        managedURL: URL = managedFileURL
    ) throws {
        guard FileManager.default.fileExists(atPath: managedURL.path) else { return }
        var entries = parseManagedEntries(from: managedURL)
        guard entries.removeValue(forKey: alias) != nil else { return }
        try writeManagedEntries(entries, to: managedURL)
    }

    private static func parseManagedEntries(from url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        var currentAlias: String?
        var currentLines: [String] = []

        func flush() {
            if let a = currentAlias, !currentLines.isEmpty {
                map[a] = currentLines.joined(separator: "\n")
            }
            currentAlias = nil
            currentLines = []
        }

        for raw in text.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.lowercased().hasPrefix("host ") {
                flush()
                let alias = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !alias.isEmpty {
                    currentAlias = alias
                    currentLines = [trimmed]
                }
            } else if currentAlias != nil {
                currentLines.append("    " + trimmed)
            }
        }
        flush()
        return map
    }

    private static func writeManagedEntries(_ entries: [String: String], to url: URL) throws {
        var out = "# Managed by Retunnel (activated outer relay hosts — safe to edit or remove)\n"
        for key in entries.keys.sorted() {
            if let block = entries[key] {
                out += "\n" + block + "\n"
            }
        }
        try out.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func ensureIncludeLine(in mainConfigURL: URL) throws {
        let fm = FileManager.default
        let existing = (try? String(contentsOf: mainConfigURL, encoding: .utf8)) ?? ""
        let alreadyIncluded = existing.components(separatedBy: .newlines).contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.lowercased() == includeDirective.lowercased()
                || t.lowercased() == "include retunnel.conf"
        }
        guard !alreadyIncluded else { return }

        let updated = existing.isEmpty
            ? "\(includeDirective)\n"
            : "\(includeDirective)\n\n\(existing)"
        try updated.write(to: mainConfigURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mainConfigURL.path)
    }
}
