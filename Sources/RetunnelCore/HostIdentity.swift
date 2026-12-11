import CryptoKit
import Darwin
import Foundation

/// Physical machine identity in a pure-SSH world (no remote daemon required).
/// Combines SSHD host key SHA-256 fingerprints, canonical endpoint (`host:port`),
/// and probed short hostname so topology intersections never split or self-loop nodes.
public struct HostIdentity: Equatable, Hashable, Sendable {
    public var canonicalHost: String?
    public var port: Int
    public var remoteHostname: String?
    public var hostKeyFingerprints: Set<String>

    public init(
        canonicalHost: String? = nil,
        port: Int = 22,
        remoteHostname: String? = nil,
        hostKeyFingerprints: Set<String> = []
    ) {
        self.canonicalHost = Self.normalizeHost(canonicalHost)
        self.port = port
        self.remoteHostname = Self.normalizeHostname(remoteHostname)
        self.hostKeyFingerprints = hostKeyFingerprints
    }

    public static func normalizeHost(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty else {
            return nil
        }
        if s.hasPrefix("["), s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        return s.isEmpty ? nil : s
    }

    public static func normalizeHostname(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty else {
            return nil
        }
        return s
    }

    public var isLoopbackHost: Bool {
        guard let h = canonicalHost else { return false }
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "0.0.0.0"
    }

    /// Canonical `host:port` key when the host is a non-loopback concrete endpoint.
    public var endpointKey: String? {
        guard let h = canonicalHost, !h.isEmpty, !isLoopbackHost else { return nil }
        return "\(h):\(port)"
    }

    public var primaryFingerprint: String? {
        hostKeyFingerprints.sorted().first
    }

    /// Compact display fingerprint (e.g. `SHA256:AbCd12…89Xy`) for inspector badges.
    public var shortFingerprint: String? {
        guard let fp = primaryFingerprint else { return nil }
        let body = fp.hasPrefix("SHA256:") ? String(fp.dropFirst(7)) : fp
        guard body.count > 12 else { return fp }
        return "SHA256:\(body.prefix(6))…\(body.suffix(4))"
    }

    /// Returns true if two identities provably refer to the same physical machine.
    public func matchesPhysically(_ other: HostIdentity) -> Bool {
        if !hostKeyFingerprints.isEmpty,
           !other.hostKeyFingerprints.isEmpty,
           !hostKeyFingerprints.isDisjoint(with: other.hostKeyFingerprints) {
            return true
        }
        if let a = endpointKey, let b = other.endpointKey, a == b {
            return true
        }
        return false
    }

    public func merged(with other: HostIdentity) -> HostIdentity {
        HostIdentity(
            canonicalHost: other.canonicalHost ?? canonicalHost,
            port: other.port != 22 ? other.port : port,
            remoteHostname: other.remoteHostname ?? remoteHostname,
            hostKeyFingerprints: hostKeyFingerprints.union(other.hostKeyFingerprints)
        )
    }
}

/// Snapshot of the local Mac's own SSH host keys, active interface IPs (LAN + Tailscale),
/// and hostnames so remote discovery never misidentifies `This Mac` as an outer ghost host.
public struct LocalMachineIdentity: Sendable, Equatable {
    public let hostKeyFingerprints: Set<String>
    public let localAddresses: Set<String>
    public let localHostnames: Set<String>

    public init(
        hostKeyFingerprints: Set<String>,
        localAddresses: Set<String>,
        localHostnames: Set<String>
    ) {
        self.hostKeyFingerprints = hostKeyFingerprints
        self.localAddresses = Set(localAddresses.compactMap(HostIdentity.normalizeHost))
        self.localHostnames = Set(localHostnames.compactMap(HostIdentity.normalizeHostname))
    }

    public static func current() -> LocalMachineIdentity {
        var fps = Set<String>()
        let pubPaths = [
            "/etc/ssh/ssh_host_ed25519_key.pub",
            "/etc/ssh/ssh_host_rsa_key.pub",
            "/etc/ssh/ssh_host_ecdsa_key.pub"
        ]
        for path in pubPaths {
            if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                for line in text.components(separatedBy: .newlines) {
                    if let fp = SSHHostKeyHelper.fingerprintSHA256(fromOpenSSHPublicKeyLine: line) {
                        fps.insert(fp)
                    }
                }
            }
        }

        let addrs = collectLocalInterfaceAddresses()
        var names = Set<String>()
        let fullHost = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !fullHost.isEmpty {
            names.insert(fullHost)
            if let dot = fullHost.firstIndex(of: ".") {
                let short = String(fullHost[..<dot])
                if !short.isEmpty { names.insert(short) }
            }
        }
        if let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !localized.isEmpty {
            names.insert(localized)
        }

        return LocalMachineIdentity(
            hostKeyFingerprints: fps,
            localAddresses: addrs,
            localHostnames: names
        )
    }

    public var asHostIdentity: HostIdentity {
        HostIdentity(
            canonicalHost: "127.0.0.1",
            port: 22,
            remoteHostname: localHostnames.sorted().first,
            hostKeyFingerprints: hostKeyFingerprints
        )
    }

    /// Returns true if a remote host entry (alias, hostName, or known fingerprints) points back to This Mac.
    public func matches(alias: String, hostName: String?, fingerprints: Set<String> = []) -> Bool {
        if !fingerprints.isEmpty && !hostKeyFingerprints.isEmpty && !fingerprints.isDisjoint(with: hostKeyFingerprints) {
            return true
        }
        if let h = HostIdentity.normalizeHost(hostName) {
            if h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "0.0.0.0" {
                return true
            }
            if localAddresses.contains(h) || localHostnames.contains(h) {
                return true
            }
            if h.hasSuffix(".local") {
                let stripped = String(h.dropLast(6))
                if localHostnames.contains(stripped) { return true }
            }
        } else if let a = HostIdentity.normalizeHost(alias) {
            if localAddresses.contains(a) || localHostnames.contains(a) {
                return true
            }
        }
        return false
    }

    private static func collectLocalInterfaceAddresses() -> Set<String> {
        var result = Set<String>()
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return result }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            if isUp, let sa = current.pointee.ifa_addr {
                let family = Int32(sa.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let saLen: socklen_t = family == AF_INET
                        ? socklen_t(MemoryLayout<sockaddr_in>.size)
                        : socklen_t(MemoryLayout<sockaddr_in6>.size)
                    if getnameinfo(sa, saLen, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        var ip = String(cString: hostBuf).lowercased()
                        // Strip IPv6 zone suffix (e.g. fe80::1%en0)
                        if let pct = ip.firstIndex(of: "%") {
                            ip = String(ip[..<pct])
                        }
                        if !ip.isEmpty && !ip.hasPrefix("fe80:") && !ip.hasPrefix("169.254.") {
                            result.insert(ip)
                        }
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return result
    }
}

/// Pure-Swift OpenSSH public-key / `known_hosts` fingerprint helpers (zero subprocess overhead).
public enum SSHHostKeyHelper {
    public static var defaultKnownHostsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("known_hosts")
    }

    /// Computes OpenSSH-compatible `SHA256:<base64-no-pad>` fingerprint from an OpenSSH public key line.
    public static func fingerprintSHA256(fromOpenSSHPublicKeyLine line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2 else { return nil }
        let keyType = String(parts[0])
        guard keyType.hasPrefix("ssh-") || keyType.hasPrefix("ecdsa-") || keyType.hasPrefix("sk-") else {
            return nil
        }
        guard let blob = Data(base64Encoded: String(parts[1])), !blob.isEmpty else { return nil }
        return fingerprintSHA256(keyBlob: blob)
    }

    public static func fingerprintSHA256(keyBlob: Data) -> String {
        let digest = SHA256.hash(data: keyBlob)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    /// Loads non-hashed `host:port -> Set<SHA256:...>` fingerprints from `~/.ssh/known_hosts`.
    public static func loadKnownHostFingerprints(from url: URL = defaultKnownHostsURL) -> [String: Set<String>] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return parseKnownHosts(text)
    }

    public static func parseKnownHosts(_ text: String) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            var tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if tokens.first?.hasPrefix("@") == true {
                // Skip markers like `@revoked` or `@cert-authority`
                if tokens.first == "@revoked" { continue }
                tokens.removeFirst()
            }
            guard tokens.count >= 3 else { continue }
            let hostField = tokens[0]
            guard !hostField.hasPrefix("|1|") else { continue } // Hashed hostnames cannot be reversed
            let pubLine = "\(tokens[1]) \(tokens[2])"
            guard let fp = fingerprintSHA256(fromOpenSSHPublicKeyLine: pubLine) else { continue }

            for pattern in hostField.split(separator: ",") {
                let raw = String(pattern).trimmingCharacters(in: .whitespaces).lowercased()
                guard !raw.isEmpty, !raw.hasPrefix("!"), !raw.contains("*"), !raw.contains("?") else { continue }
                if let key = normalizeKnownHostPattern(raw) {
                    map[key, default: []].insert(fp)
                }
            }
        }
        return map
    }

    private static func normalizeKnownHostPattern(_ raw: String) -> String? {
        if raw.hasPrefix("["), let close = raw.firstIndex(of: "]") {
            let host = String(raw[raw.index(after: raw.startIndex)..<close])
            let rest = raw[raw.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()), port > 0, port <= 65535 {
                return "\(host):\(port)"
            }
            return "\(host):22"
        }
        return "\(raw):22"
    }

    /// Parses structured probe lines emitted by our read-only SSH identity probe:
    /// `RTID:<short-hostname>` and `RTFP:SHA256:<fingerprint>`.
    public static func parseProbeIdentityOutput(_ text: String) -> (hostname: String?, fingerprints: Set<String>) {
        var hostname: String?
        var fps = Set<String>()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("RTID:") {
                let val = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { hostname = val }
            } else if line.hasPrefix("RTFP:") {
                let val = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if val.hasPrefix("SHA256:"), val.count > 12 {
                    fps.insert(val)
                }
            } else if line.hasPrefix("RTPUB:") {
                let pub = String(line.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let fp = fingerprintSHA256(fromOpenSSHPublicKeyLine: pub) {
                    fps.insert(fp)
                }
            }
        }
        return (hostname, fps)
    }

    /// Builds initial best-effort `HostIdentity` for a node using `~/.ssh/config` + `~/.ssh/known_hosts`.
    public static func seedIdentity(
        for node: SSHNode,
        knownHosts: [String: Set<String>],
        localIdentity: LocalMachineIdentity
    ) -> HostIdentity {
        if node.isLocal {
            return localIdentity.asHostIdentity
        }
        let host = HostIdentity.normalizeHost(node.hostName ?? node.alias)
        var fps = Set<String>()
        if let h = host, let found = knownHosts["\(h):\(node.port)"] {
            fps.formUnion(found)
        }
        let aliasKey = "\(node.alias.lowercased()):\(node.port)"
        if let found = knownHosts[aliasKey] {
            fps.formUnion(found)
        }
        return HostIdentity(
            canonicalHost: host,
            port: node.port,
            remoteHostname: nil,
            hostKeyFingerprints: fps
        )
    }
}
