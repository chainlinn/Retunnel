import Foundation

public enum RemoteHostDiscovery {
    private static let loopbackNames: Set<String> = [
        "localhost", "127.0.0.1", "::1", "0.0.0.0"
    ]

    /// Extracts candidate outer hosts from a remote node's `~/.ssh/config`, filtering out
    /// wildcards, loopbacks, unsafe aliases, and hosts already present on this Mac.
    public static func parseDiscoveredHosts(
        configText: String,
        viaNode: SSHNode,
        existingNodes: [SSHNode]
    ) -> [DiscoveredGhostHost] {
        let parsed = SSHConfigParser.parse(configText: configText)
        let existingAliases = Set(existingNodes.map { $0.alias.lowercased() })
        let existingIds = Set(existingNodes.map { $0.id.lowercased() })

        var results: [DiscoveredGhostHost] = []
        var seen = Set<String>()

        for node in parsed.nodes where !node.isLocal {
            let alias = node.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeToken(alias) else { continue }
            let lowerAlias = alias.lowercased()
            if existingAliases.contains(lowerAlias) || existingIds.contains(lowerAlias) {
                continue
            }
            if lowerAlias == viaNode.alias.lowercased() {
                continue
            }
            let target = (node.hostName ?? alias).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if loopbackNames.contains(target) || loopbackNames.contains(lowerAlias) {
                continue
            }
            guard seen.insert(lowerAlias).inserted else { continue }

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
        return results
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
            throw NSError(domain: "RetunnelSSHConfigSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "主机别名包含不安全字符"])
        }
        if let h = hostName, !h.isEmpty, !RemoteHostDiscovery.isSafeToken(h) {
            throw NSError(domain: "RetunnelSSHConfigSync", code: 2, userInfo: [NSLocalizedDescriptionKey: "HostName 包含不安全字符"])
        }
        if let u = user, !u.isEmpty, !RemoteHostDiscovery.isSafeToken(u) {
            throw NSError(domain: "RetunnelSSHConfigSync", code: 3, userInfo: [NSLocalizedDescriptionKey: "User 包含不安全字符"])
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
