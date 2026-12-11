import Foundation

public enum SSHConfigParser {
    private enum ProxyDirective: Sendable {
        case jump(String)
        case command(String)
    }

    private struct HostBlock {
        let patterns: [String]
        var hostName: String?
        var user: String?
        var port: Int?
        var firstProxy: ProxyDirective?
    }

    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config")
    }

    public static func loadTopology(from url: URL = defaultConfigURL) -> SSHTopology {
        var stack: [String] = []
        var blocks: [HostBlock] = []
        let sshRoot = url.deletingLastPathComponent()
        parseFile(url: url, sshRoot: sshRoot, depth: 0, stack: &stack, into: &blocks)
        return buildTopology(from: blocks)
    }

    public static func parse(configText: String) -> SSHTopology {
        var blocks: [HostBlock] = []
        parseText(configText, sshRoot: nil, depth: 0, stack: nil, into: &blocks)
        return buildTopology(from: blocks)
    }

    private static func parseFile(
        url: URL,
        sshRoot: URL,
        depth: Int,
        stack: inout [String],
        into blocks: inout [HostBlock]
    ) {
        guard depth <= 5 else { return }
        let standardized = url.standardizedFileURL.path
        guard !stack.contains(standardized) else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }

        stack.append(standardized)
        var localStack = stack
        parseText(text, sshRoot: sshRoot, depth: depth, stack: &localStack, into: &blocks)
        stack.removeLast()
    }

    private static func parseText(
        _ text: String,
        sshRoot: URL?,
        depth: Int,
        stack: UnsafeMutablePointer<[String]>?,
        into blocks: inout [HostBlock]
    ) {
        // OpenSSH treats options before any `Host`/`Match` as unconditional global defaults (`Host *`).
        var current: HostBlock? = HostBlock(patterns: ["*"])
        var inMatchBlock = false

        func flush() {
            if let b = current {
                // Only keep implicit leading block if it actually carried options
                let isEmptyImplicit = b.patterns == ["*"]
                    && b.hostName == nil && b.user == nil && b.port == nil && b.firstProxy == nil
                if !isEmptyImplicit {
                    blocks.append(b)
                }
                current = nil
            }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let (keyRaw, valRaw) = splitKeyValue(line)
            let key = keyRaw.lowercased()
            let val = valRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty else { continue }

            if key == "include" {
                // Keep lexical context for subsequent lines in the same Host block if inside one
                let savedPatterns = current?.patterns
                let savedMatch = inMatchBlock
                flush()
                if !savedMatch, let sshRoot, let stackPtr = stack {
                    for pattern in splitTokens(val) {
                        for fileURL in expandIncludePattern(pattern, sshRoot: sshRoot) {
                            var s = stackPtr.pointee
                            parseFile(url: fileURL, sshRoot: sshRoot, depth: depth + 1, stack: &s, into: &blocks)
                            stackPtr.pointee = s
                        }
                    }
                }
                inMatchBlock = savedMatch
                if !savedMatch, let pats = savedPatterns {
                    current = HostBlock(patterns: pats)
                }
                continue
            }

            if key == "match" {
                flush()
                inMatchBlock = true
                continue
            }

            if key == "host" {
                flush()
                inMatchBlock = false
                let pats = splitTokens(val)
                if !pats.isEmpty {
                    current = HostBlock(patterns: pats)
                }
                continue
            }

            guard !inMatchBlock else { continue }
            guard var b = current else { continue }
            switch key {
            case "hostname":
                if b.hostName == nil { b.hostName = unquote(val) }
            case "user":
                if b.user == nil { b.user = unquote(val) }
            case "port":
                if b.port == nil, let p = Int(unquote(val)), p > 0, p <= 65535 {
                    b.port = p
                }
            case "proxyjump":
                if b.firstProxy == nil { b.firstProxy = .jump(unquote(val)) }
            case "proxycommand":
                if b.firstProxy == nil { b.firstProxy = .command(unquote(val)) }
            default:
                break
            }
            current = b
        }
        flush()
    }

    private static func buildTopology(from blocks: [HostBlock]) -> SSHTopology {
        var concreteOrder: [String] = []
        var seenConcrete = Set<String>()
        for b in blocks {
            for pat in b.patterns {
                // Reject wildcards, negations, and option-shaped aliases (`-foo`)
                guard !pat.hasPrefix("!"), !pat.hasPrefix("-"), !containsWildcard(pat) else { continue }
                if seenConcrete.insert(pat).inserted {
                    concreteOrder.append(pat)
                }
            }
        }

        let localID = SSHNode.localNodeID
        var nodes: [SSHNode] = [SSHNode.local()]
        var nodeIds = Set<String>([localID])

        for alias in concreteOrder {
            var hostName: String?
            var user: String?
            var port: Int?
            var firstProxy: ProxyDirective?

            for b in blocks where hostMatches(alias: alias, patterns: b.patterns) {
                if hostName == nil, let v = b.hostName { hostName = v }
                if user == nil, let v = b.user { user = v }
                if port == nil, let v = b.port { port = v }
                if firstProxy == nil, let v = b.firstProxy { firstProxy = v }
            }

            let jumpChain = parseJumpChain(proxy: firstProxy)
            let node = SSHNode(
                id: alias,
                alias: alias,
                displayName: alias,
                hostName: hostName,
                user: user,
                port: port ?? 22,
                proxyJumpChain: jumpChain,
                isLocal: false
            )
            nodes.append(node)
            nodeIds.insert(alias)
        }

        // Synthesize implicit jump nodes referenced by ProxyJump if not explicitly declared
        var extraNodes: [SSHNode] = []
        for n in nodes where !n.isLocal {
            for hop in n.proxyJumpChain {
                let hopAlias = stripUserAndPort(hop)
                if !hopAlias.isEmpty && !hopAlias.hasPrefix("-") && !nodeIds.contains(hopAlias) {
                    nodeIds.insert(hopAlias)
                    extraNodes.append(SSHNode(id: hopAlias, alias: hopAlias, displayName: hopAlias))
                }
            }
        }
        nodes.append(contentsOf: extraNodes)

        var edges: [SSHStaticEdge] = []
        var seenEdges = Set<String>()
        func addEdge(from: String, to: String) {
            guard from != to else { return }
            let e = SSHStaticEdge(from: from, to: to)
            if seenEdges.insert(e.id).inserted {
                edges.append(e)
            }
        }

        // Index declared chains so a jump host that itself has a ProxyJump does not gain a fake shortcut from local
        let hasOwnJump = Set(nodes.filter { !$0.proxyJumpChain.isEmpty }.map(\.id))

        for n in nodes where !n.isLocal {
            let hops = n.proxyJumpChain.map(stripUserAndPort).filter { !$0.isEmpty && $0 != n.id }
            if hops.isEmpty {
                addEdge(from: localID, to: n.id)
            } else {
                var prev = localID
                for (i, hop) in hops.enumerated() {
                    if i == 0 && hasOwnJump.contains(hop) {
                        prev = hop
                        continue
                    }
                    addEdge(from: prev, to: hop)
                    prev = hop
                }
                addEdge(from: prev, to: n.id)
            }
        }

        return SSHTopology(nodes: nodes, staticEdges: edges)
    }

    private static func parseJumpChain(proxy: ProxyDirective?) -> [String] {
        guard let proxy else { return [] }
        switch proxy {
        case .jump(let raw):
            let pj = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if pj.isEmpty || pj.lowercased() == "none" { return [] }
            return pj.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .command(let pc):
            let trimmed = pc.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "none" { return [] }
            if trimmed.lowercased().contains("ssh") {
                let toks = splitTokens(trimmed)
                if let wIdx = toks.firstIndex(of: "-W"), wIdx + 2 < toks.count {
                    let candidate = toks.last ?? ""
                    if !candidate.isEmpty && !candidate.hasPrefix("-") && !candidate.contains("%") {
                        return [candidate]
                    }
                }
            }
            return []
        }
    }

    private static func stripUserAndPort(_ hop: String) -> String {
        var s = hop.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("ssh://") {
            s = String(s.dropFirst(6))
        }
        if let at = s.lastIndex(of: "@") {
            s = String(s[s.index(after: at)...])
        }
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            return String(s[s.index(after: s.startIndex)..<close])
        }
        // Only strip `:port` when there is a single colon (don't corrupt bare IPv6 literals)
        if s.filter({ $0 == ":" }).count == 1,
           let colon = s.lastIndex(of: ":"),
           Int(s[s.index(after: colon)...]) != nil {
            return String(s[..<colon])
        }
        return s
    }

    private static func hostMatches(alias: String, patterns: [String]) -> Bool {
        var matched = false
        for pat in patterns {
            if pat.hasPrefix("!") {
                let sub = String(pat.dropFirst())
                if wildcardMatch(alias, pattern: sub) { return false }
            } else if wildcardMatch(alias, pattern: pat) {
                matched = true
            }
        }
        return matched
    }

    private static func containsWildcard(_ s: String) -> Bool {
        s.contains("*") || s.contains("?")
    }

    private static func wildcardMatch(_ text: String, pattern: String) -> Bool {
        if pattern == "*" { return true }
        if !containsWildcard(pattern) { return text == pattern }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        var out = ""
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
                out.append(ch)
            } else if ch == "#" && !inQuotes {
                break
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func splitKeyValue(_ line: String) -> (String, String) {
        for (i, ch) in line.enumerated() {
            if ch == " " || ch == "\t" || ch == "=" {
                let idx = line.index(line.startIndex, offsetBy: i)
                let k = String(line[..<idx])
                var rest = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("=") {
                    rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                return (k, rest)
            }
        }
        return (line, "")
    }

    private static func splitTokens(_ str: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        var inQuotes = false
        for ch in str {
            if ch == "\"" {
                inQuotes.toggle()
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if !cur.isEmpty {
                    tokens.append(cur)
                    cur = ""
                }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { tokens.append(cur) }
        return tokens
    }

    private static func unquote(_ s: String) -> String {
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func expandIncludePattern(_ pattern: String, sshRoot: URL) -> [URL] {
        let expanded: String
        if pattern.hasPrefix("~/") {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path + String(pattern.dropFirst())
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            // OpenSSH resolves relative user Include patterns against ~/.ssh
            expanded = sshRoot.appendingPathComponent(pattern).path
        }

        var gt = glob_t()
        defer { globfree(&gt) }
        guard glob(expanded, GLOB_TILDE | GLOB_BRACE, nil, &gt) == 0 else { return [] }
        var urls: [URL] = []
        let count = Int(gt.gl_pathc)
        if let paths = gt.gl_pathv {
            for i in 0..<count {
                if let cStr = paths[i] {
                    let path = String(cString: cStr)
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                        urls.append(URL(fileURLWithPath: path))
                    }
                }
            }
        }
        return urls.sorted { $0.path < $1.path }
    }
}
