import Foundation

public enum SSHConfigParser {
    private struct HostBlock {
        let patterns: [String]
        var hostName: String?
        var user: String?
        var port: Int?
        var proxyJump: String?
        var proxyCommand: String?
    }

    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config")
    }

    public static func loadTopology(from url: URL = defaultConfigURL) -> SSHTopology {
        var visited = Set<String>()
        var blocks: [HostBlock] = []
        parseFile(url: url, baseDir: url.deletingLastPathComponent(), depth: 0, visited: &visited, into: &blocks)
        return buildTopology(from: blocks)
    }

    public static func parse(configText: String) -> SSHTopology {
        var blocks: [HostBlock] = []
        parseText(configText, baseDir: nil, depth: 0, visited: nil, into: &blocks)
        return buildTopology(from: blocks)
    }

    private static func parseFile(
        url: URL,
        baseDir: URL,
        depth: Int,
        visited: inout Set<String>,
        into blocks: inout [HostBlock]
    ) {
        guard depth <= 5 else { return }
        let standardized = url.standardizedFileURL.path
        guard !visited.contains(standardized) else { return }
        visited.insert(standardized)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }

        var localVisited = visited
        parseText(text, baseDir: baseDir, depth: depth, visited: &localVisited, into: &blocks)
        visited = localVisited
    }

    private static func parseText(
        _ text: String,
        baseDir: URL?,
        depth: Int,
        visited: UnsafeMutablePointer<Set<String>>?,
        into blocks: inout [HostBlock]
    ) {
        var current: HostBlock?
        var inMatchBlock = false

        func flush() {
            if let b = current {
                blocks.append(b)
                current = nil
            }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            let (keyRaw, valRaw) = splitKeyValue(line)
            let key = keyRaw.lowercased()
            let val = valRaw.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !val.isEmpty else { continue }

            if key == "include" {
                flush()
                inMatchBlock = false
                if let baseDir, let visitedPtr = visited {
                    for pattern in splitTokens(val) {
                        for fileURL in expandIncludePattern(pattern, baseDir: baseDir) {
                            var v = visitedPtr.pointee
                            parseFile(url: fileURL, baseDir: fileURL.deletingLastPathComponent(), depth: depth + 1, visited: &v, into: &blocks)
                            visitedPtr.pointee = v
                        }
                    }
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
                if b.proxyJump == nil { b.proxyJump = unquote(val) }
            case "proxycommand":
                if b.proxyCommand == nil { b.proxyCommand = unquote(val) }
            default:
                break
            }
            current = b
        }
        flush()
    }

    private static func buildTopology(from blocks: [HostBlock]) -> SSHTopology {
        // Collect unique concrete host aliases in declaration order (ignoring wildcard patterns)
        var concreteOrder: [String] = []
        var seenConcrete = Set<String>()
        for b in blocks {
            for pat in b.patterns {
                guard !pat.hasPrefix("!"), !containsWildcard(pat) else { continue }
                if seenConcrete.insert(pat).inserted {
                    concreteOrder.append(pat)
                }
            }
        }

        // Resolve OpenSSH first-match-wins options for each concrete host
        var nodes: [SSHNode] = [SSHNode.local()]
        var nodeIds = Set<String>(["local"])

        for alias in concreteOrder {
            var hostName: String?
            var user: String?
            var port: Int?
            var proxyJump: String?
            var proxyCommand: String?

            for b in blocks where hostMatches(alias: alias, patterns: b.patterns) {
                if hostName == nil, let v = b.hostName { hostName = v }
                if user == nil, let v = b.user { user = v }
                if port == nil, let v = b.port { port = v }
                if proxyJump == nil, let v = b.proxyJump { proxyJump = v }
                if proxyCommand == nil, let v = b.proxyCommand { proxyCommand = v }
            }

            let jumpChain = parseJumpChain(proxyJump: proxyJump, proxyCommand: proxyCommand)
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

        // Also synthesize implicit jump nodes referenced by ProxyJump if not explicitly declared
        var extraNodes: [SSHNode] = []
        for n in nodes where !n.isLocal {
            for hop in n.proxyJumpChain where !hop.isEmpty && !nodeIds.contains(hop) {
                let hopAlias = stripUserAndPort(hop)
                if !hopAlias.isEmpty && !nodeIds.contains(hopAlias) {
                    nodeIds.insert(hopAlias)
                    extraNodes.append(SSHNode(id: hopAlias, alias: hopAlias, displayName: hopAlias))
                }
            }
        }
        nodes.append(contentsOf: extraNodes)

        // Build directed static reachability edges
        var edges: [SSHStaticEdge] = []
        var seenEdges = Set<String>()
        func addEdge(from: String, to: String) {
            guard from != to else { return }
            let e = SSHStaticEdge(from: from, to: to)
            if seenEdges.insert(e.id).inserted {
                edges.append(e)
            }
        }

        for n in nodes where !n.isLocal {
            let hops = n.proxyJumpChain.map(stripUserAndPort).filter { !$0.isEmpty && $0 != n.id }
            if hops.isEmpty {
                addEdge(from: "local", to: n.id)
            } else {
                var prev = "local"
                for hop in hops {
                    addEdge(from: prev, to: hop)
                    prev = hop
                }
                addEdge(from: prev, to: n.id)
            }
        }

        return SSHTopology(nodes: nodes, staticEdges: edges)
    }

    private static func parseJumpChain(proxyJump: String?, proxyCommand: String?) -> [String] {
        if let pj = proxyJump?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pj.isEmpty,
           pj.lowercased() != "none" {
            return pj.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        // Detect classic `ProxyCommand ssh ... -W %h:%p <jumpHost>`
        if let pc = proxyCommand, pc.lowercased().contains("ssh") {
            let toks = splitTokens(pc)
            if let wIdx = toks.firstIndex(of: "-W"), wIdx + 2 < toks.count {
                let candidate = toks.last ?? ""
                if !candidate.isEmpty && !candidate.hasPrefix("-") && !candidate.contains("%") {
                    return [candidate]
                }
            }
        }
        return []
    }

    private static func stripUserAndPort(_ hop: String) -> String {
        var s = hop.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = s.lastIndex(of: "@") {
            s = String(s[s.index(after: at)...])
        }
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            return String(s[s.index(after: s.startIndex)..<close])
        }
        if let colon = s.lastIndex(of: ":"), Int(s[s.index(after: colon)...]) != nil {
            s = String(s[..<colon])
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

    private static func expandIncludePattern(_ pattern: String, baseDir: URL) -> [URL] {
        let expanded: String
        if pattern.hasPrefix("~/") {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path + String(pattern.dropFirst())
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = baseDir.appendingPathComponent(pattern).path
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
