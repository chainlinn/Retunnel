import Darwin
import Foundation

public enum AgentRelayMode: Equatable, Sendable {
    /// Scoped to only the specific public key(s) matching the provider host.
    case scopedKey(count: Int)
    /// Relays read-only signing via the active macOS SSH agent (mutations blocked).
    case readOnlySessionAgent
    /// Agent socket forwarding disabled or rejected by remote sshd; falls back to consumer credentials.
    case unavailable(reason: String)

    public var isActive: Bool {
        switch self {
        case .scopedKey, .readOnlySessionAgent: return true
        case .unavailable: return false
        }
    }

    public var badgeText: String {
        switch self {
        case .scopedKey: return L10n.tr("单密钥免密", "Scoped Key")
        case .readOnlySessionAgent: return L10n.tr("免密代理", "Read-Only Agent")
        case .unavailable: return L10n.tr("需远端认证", "Remote Auth")
        }
    }
}

/// Pure-Swift, read-only, key-scoped SSH Agent Unix-socket filter.
///
/// Sits between the consumer's reverse-forwarded `-R /tmp/rt-a-xxxx.sock` and the Mac's
/// upstream SSH agent. Only allows `REQUEST_IDENTITIES (11)` and `SIGN_REQUEST (13)`
/// for the permitted public-key blobs; all mutating opcodes (add/remove/lock) are rejected.
public final class ScopedSSHAgentProxy: @unchecked Sendable {
    private static let msgFailure: UInt8 = 5
    private static let msgRequestIdentities: UInt8 = 11
    private static let msgIdentitiesAnswer: UInt8 = 12
    private static let msgSignRequest: UInt8 = 13
    private static let msgSignResponse: UInt8 = 14
    private static let maxFrameSize: Int = 256 * 1024

    public let localSocketPath: String
    public let mode: AgentRelayMode
    private let upstreamSocketPath: String
    private let allowedKeyBlobs: Set<Data>? // nil = allow any upstream key (still read-only)

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var activeClientFDs = Set<Int32>()
    private var stopped = false
    private let queue = DispatchQueue(label: "dev.retunnel.agent-proxy", qos: .userInitiated, attributes: .concurrent)

    public init(
        localSocketPath: String,
        upstreamSocketPath: String,
        allowedKeyBlobs: Set<Data>?,
        mode: AgentRelayMode
    ) {
        self.localSocketPath = localSocketPath
        self.upstreamSocketPath = upstreamSocketPath
        self.allowedKeyBlobs = allowedKeyBlobs
        self.mode = mode
    }

    deinit {
        stop()
    }

    public func start() throws {
        unlink(localSocketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "ScopedSSHAgentProxy", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to create Unix socket"])
        }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(localSocketPath.utf8)
        guard bytes.count < maxLen else {
            Darwin.close(fd)
            throw NSError(domain: "ScopedSSHAgentProxy", code: 1, userInfo: [NSLocalizedDescriptionKey: "Socket path too long"])
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, b) in bytes.enumerated() {
                rawBuf[i] = b
            }
            rawBuf[bytes.count] = 0
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: "ScopedSSHAgentProxy", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to bind agent proxy socket (\(err))"])
        }
        chmod(localSocketPath, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(localSocketPath)
            throw NSError(domain: "ScopedSSHAgentProxy", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to listen on agent proxy socket"])
        }

        lock.lock()
        listenFD = fd
        stopped = false
        lock.unlock()

        queue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        lock.lock()
        if stopped && listenFD < 0 && activeClientFDs.isEmpty {
            lock.unlock()
            return
        }
        stopped = true
        let lfd = listenFD
        listenFD = -1
        let clients = activeClientFDs
        activeClientFDs.removeAll()
        lock.unlock()

        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        for cfd in clients {
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
        unlink(localSocketPath)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop(listenFD: Int32) {
        while !isStopped() {
            var peer = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let cfd = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &peerLen)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }
            var one: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            lock.lock()
            if stopped {
                lock.unlock()
                Darwin.close(cfd)
                break
            }
            activeClientFDs.insert(cfd)
            lock.unlock()

            queue.async { [weak self] in
                self?.handleClient(cfd: cfd)
            }
        }
    }

    private func handleClient(cfd: Int32) {
        defer {
            lock.lock()
            activeClientFDs.remove(cfd)
            lock.unlock()
            Darwin.close(cfd)
        }

        // Open a fresh upstream connection per client session
        guard let ufd = Self.connectUnix(upstreamSocketPath) else { return }
        defer { Darwin.close(ufd) }

        while !isStopped() {
            guard let req = Self.readFrame(fd: cfd) else { break }
            guard let msgType = req.first else { break }

            let reply: Data
            switch msgType {
            case Self.msgRequestIdentities:
                reply = handleRequestIdentities(req: req, upstreamFD: ufd)
            case Self.msgSignRequest:
                reply = handleSignRequest(req: req, upstreamFD: ufd)
            default:
                // Strictly block ADD/REMOVE/LOCK/UNLOCK and any mutating opcodes
                reply = Data([Self.msgFailure])
            }

            if !Self.writeFrame(fd: cfd, payload: reply) {
                break
            }
        }
    }

    private func handleRequestIdentities(req: Data, upstreamFD: Int32) -> Data {
        guard Self.writeFrame(fd: upstreamFD, payload: req),
              let resp = Self.readFrame(fd: upstreamFD) else {
            return Data([Self.msgFailure])
        }
        guard let allowed = allowedKeyBlobs else {
            return resp
        }
        guard let entries = Self.parseIdentitiesAnswer(resp) else {
            return Data([Self.msgFailure])
        }
        let filtered = entries.filter { allowed.contains($0.blob) }
        return Self.encodeIdentitiesAnswer(filtered)
    }

    private func handleSignRequest(req: Data, upstreamFD: Int32) -> Data {
        if let allowed = allowedKeyBlobs {
            // Payload: [type:1][key_blob:string][data:string][flags:uint32]
            guard let (blob, _) = Self.readSSHString(from: req, offset: 1),
                  allowed.contains(blob) else {
                return Data([Self.msgFailure])
            }
        }
        guard Self.writeFrame(fd: upstreamFD, payload: req),
              let resp = Self.readFrame(fd: upstreamFD) else {
            return Data([Self.msgFailure])
        }
        return resp
    }

    // MARK: - SSH Agent Wire Protocol Helpers (public for unit testing)

    public static func parseIdentitiesAnswer(_ payload: Data) -> [(blob: Data, comment: Data)]? {
        guard payload.count >= 5, payload[0] == msgIdentitiesAnswer else { return nil }
        guard let count = readUInt32BE(from: payload, offset: 1) else { return nil }
        guard count <= 1024 else { return nil }
        var offset = 5
        var out: [(Data, Data)] = []
        out.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let (blob, next1) = readSSHString(from: payload, offset: offset),
                  let (comment, next2) = readSSHString(from: payload, offset: next1) else {
                return nil
            }
            out.append((blob, comment))
            offset = next2
        }
        return out
    }

    public static func encodeIdentitiesAnswer(_ entries: [(blob: Data, comment: Data)]) -> Data {
        var out = Data()
        out.append(msgIdentitiesAnswer)
        appendUInt32BE(UInt32(entries.count), to: &out)
        for (blob, comment) in entries {
            appendSSHString(blob, to: &out)
            appendSSHString(comment, to: &out)
        }
        return out
    }

    public static func queryUpstreamKeyBlobs(socketPath: String) -> [Data]? {
        guard let fd = connectUnix(socketPath) else { return nil }
        defer { Darwin.close(fd) }
        guard writeFrame(fd: fd, payload: Data([msgRequestIdentities])),
              let resp = readFrame(fd: fd),
              let entries = parseIdentitiesAnswer(resp) else {
            return nil
        }
        return entries.map(\.blob)
    }

    public static func parseOpenSSHPublicKeyBlob(fromText text: String) -> [Data] {
        var blobs: [Data] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            // Standard line: "<keytype> <base64> [comment]" or authorized_keys with leading options
            for i in 0..<parts.count {
                let tok = String(parts[i])
                if tok.hasPrefix("ssh-") || tok.hasPrefix("ecdsa-sha2-") || tok.hasPrefix("sk-ssh-") || tok.hasPrefix("sk-ecdsa-") {
                    if i + 1 < parts.count, let data = Data(base64Encoded: String(parts[i + 1])), data.count >= 16 {
                        blobs.append(data)
                    }
                    break
                }
            }
        }
        return blobs
    }

    // MARK: - Low-level Socket Framing

    private static func connectUnix(_ path: String) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < maxLen else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, b) in bytes.enumerated() {
                rawBuf[i] = b
            }
            rawBuf[bytes.count] = 0
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buf = Data(count: count)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while got < count {
                let n = Darwin.read(fd, base.advanced(by: got), count - got)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                got += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private static func writeExact(fd: Int32, data: Data) -> Bool {
        if data.isEmpty { return true }
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    private static func readFrame(fd: Int32) -> Data? {
        guard let hdr = readExact(fd: fd, count: 4),
              let lenU32 = readUInt32BE(from: hdr, offset: 0) else {
            return nil
        }
        let len = Int(lenU32)
        guard len > 0, len <= maxFrameSize else { return nil }
        return readExact(fd: fd, count: len)
    }

    private static func writeFrame(fd: Int32, payload: Data) -> Bool {
        var frame = Data(capacity: 4 + payload.count)
        appendUInt32BE(UInt32(payload.count), to: &frame)
        frame.append(payload)
        return writeExact(fd: fd, data: frame)
    }

    private static func readUInt32BE(from data: Data, offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[offset]) << 24
        let b1 = UInt32(data[offset + 1]) << 16
        let b2 = UInt32(data[offset + 2]) << 8
        let b3 = UInt32(data[offset + 3])
        return b0 | b1 | b2 | b3
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readSSHString(from data: Data, offset: Int) -> (Data, Int)? {
        guard let lenU32 = readUInt32BE(from: data, offset: offset) else { return nil }
        let len = Int(lenU32)
        let start = offset + 4
        let end = start + len
        guard len >= 0, end <= data.count else { return nil }
        return (data.subdata(in: start..<end), end)
    }

    private static func appendSSHString(_ blob: Data, to data: inout Data) {
        appendUInt32BE(UInt32(blob.count), to: &data)
        data.append(blob)
    }
}

/// Discovers the exact SSH key(s) & upstream agent for a provider host, then starts a scoped proxy.
public enum ScopedAgentResolver {
    public struct PreparedAgent {
        public let proxy: ScopedSSHAgentProxy
        public let isolatedAgentProcess: Process?
        public let isolatedAgentSocketPath: String?
    }

    public static func prepare(linkId: String, provider: SSHNode, overrideUpstreamAgentSocket: String? = nil) -> PreparedAgent? {
        let dir: URL
        do {
            dir = try LocalSocketHelper.bridgeSocketDirectory()
        } catch {
            return nil
        }

        let short = String(linkId.prefix(10))
        let localProxySock = dir.appendingPathComponent("a-\(short).sock").path

        // If an explicit jump-host agent socket was forwarded onto Mac for an outer jump-credential provider,
        // wrap it directly in our read-only ScopedSSHAgentProxy (mutations still strictly blocked).
        if let overrideSock = overrideUpstreamAgentSocket,
           LocalSocketHelper.isUnixSocketConnectable(overrideSock),
           let blobs = ScopedSSHAgentProxy.queryUpstreamKeyBlobs(socketPath: overrideSock),
           !blobs.isEmpty {
            let proxy = ScopedSSHAgentProxy(
                localSocketPath: localProxySock,
                upstreamSocketPath: overrideSock,
                allowedKeyBlobs: nil,
                mode: .readOnlySessionAgent
            )
            if (try? proxy.start()) != nil {
                return PreparedAgent(proxy: proxy, isolatedAgentProcess: nil, isolatedAgentSocketPath: nil)
            }
        }

        let cfg = resolveProviderKeyConfig(provider: provider)
        let candidateBlobs = loadCandidatePublicKeyBlobs(provider: provider, identityFiles: cfg.identityFiles)

        // 1. Check live upstream SSH agent (IdentityAgent from ssh -G, or SSH_AUTH_SOCK, or launchd)
        if let upstream = findUpstreamAgentSocket(preferred: cfg.identityAgent),
           let upstreamBlobs = ScopedSSHAgentProxy.queryUpstreamKeyBlobs(socketPath: upstream),
           !upstreamBlobs.isEmpty {
            let upstreamSet = Set(upstreamBlobs)
            let matched = candidateBlobs.intersection(upstreamSet)
            if !matched.isEmpty {
                let proxy = ScopedSSHAgentProxy(
                    localSocketPath: localProxySock,
                    upstreamSocketPath: upstream,
                    allowedKeyBlobs: matched,
                    mode: .scopedKey(count: matched.count)
                )
                if (try? proxy.start()) != nil {
                    return PreparedAgent(proxy: proxy, isolatedAgentProcess: nil, isolatedAgentSocketPath: nil)
                }
            }
        }

        // 2. If provider uses an unencrypted local IdentityFile not loaded in SSH_AUTH_SOCK,
        //    spin up an isolated per-link ssh-agent holding ONLY that key!
        if !cfg.identityFiles.isEmpty {
            let isolatedSock = dir.appendingPathComponent("u-\(short).sock").path
            if let (agentProc, loadedCount) = startIsolatedAgent(socketPath: isolatedSock, identityFiles: cfg.identityFiles),
               loadedCount > 0 {
                let proxy = ScopedSSHAgentProxy(
                    localSocketPath: localProxySock,
                    upstreamSocketPath: isolatedSock,
                    allowedKeyBlobs: nil, // isolated agent already holds ONLY the provider key(s)
                    mode: .scopedKey(count: loadedCount)
                )
                if (try? proxy.start()) != nil {
                    return PreparedAgent(proxy: proxy, isolatedAgentProcess: agentProc, isolatedAgentSocketPath: isolatedSock)
                }
                agentProc.terminate()
                unlink(isolatedSock)
            }
        }

        // 3. Fallback: read-only relay over active macOS SSH agent (handles 1Password / hardware / FIDO keys
        //    whose .pub files aren't stored locally in ~/.ssh)
        if let upstream = findUpstreamAgentSocket(preferred: cfg.identityAgent),
           let upstreamBlobs = ScopedSSHAgentProxy.queryUpstreamKeyBlobs(socketPath: upstream),
           !upstreamBlobs.isEmpty {
            let proxy = ScopedSSHAgentProxy(
                localSocketPath: localProxySock,
                upstreamSocketPath: upstream,
                allowedKeyBlobs: nil,
                mode: .readOnlySessionAgent
            )
            if (try? proxy.start()) != nil {
                return PreparedAgent(proxy: proxy, isolatedAgentProcess: nil, isolatedAgentSocketPath: nil)
            }
        }

        return nil
    }

    private struct ProviderKeyConfig {
        var identityFiles: [String] = []
        var identityAgent: String?
    }

    private static func resolveProviderKeyConfig(provider: SSHNode) -> ProviderKeyConfig {
        var cfg = ProviderKeyConfig()
        if provider.isLocal {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            cfg.identityFiles = [
                "\(home)/.ssh/id_ed25519",
                "\(home)/.ssh/id_ecdsa",
                "\(home)/.ssh/id_rsa"
            ].filter { FileManager.default.fileExists(atPath: $0) }
            return cfg
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-G", "--", provider.alias]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return cfg
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return cfg }

        let text = String(decoding: data, as: UTF8.self)
        var seen = Set<String>()
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let val = expandTilde(String(parts[1]).trimmingCharacters(in: .whitespaces))
            if key == "identityfile", !val.isEmpty, val != "none" {
                if seen.insert(val).inserted {
                    cfg.identityFiles.append(val)
                }
            } else if key == "identityagent", !val.isEmpty, val != "none", val != "SSH_AUTH_SOCK" {
                cfg.identityAgent = val
            }
        }
        return cfg
    }

    private static func loadCandidatePublicKeyBlobs(provider: SSHNode, identityFiles: [String]) -> Set<Data> {
        var blobs = Set<Data>()
        if provider.isLocal {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            for rel in [".ssh/authorized_keys", ".ssh/authorized_keys2"] {
                if let text = try? String(contentsOfFile: "\(home)/\(rel)", encoding: .utf8) {
                    blobs.formUnion(ScopedSSHAgentProxy.parseOpenSSHPublicKeyBlob(fromText: text))
                }
            }
            if !blobs.isEmpty { return blobs }
        }

        for path in identityFiles {
            let pubPath = path.hasSuffix(".pub") ? path : "\(path).pub"
            if let text = try? String(contentsOfFile: pubPath, encoding: .utf8) {
                blobs.formUnion(ScopedSSHAgentProxy.parseOpenSSHPublicKeyBlob(fromText: text))
            } else if FileManager.default.fileExists(atPath: path), let pubLine = extractPublicKeyNonInteractive(fromPrivateKey: path) {
                blobs.formUnion(ScopedSSHAgentProxy.parseOpenSSHPublicKeyBlob(fromText: pubLine))
            }
        }
        return blobs
    }

    private static func extractPublicKeyNonInteractive(fromPrivateKey path: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        proc.arguments = ["-y", "-P", "", "-f", path]
        proc.standardInput = FileHandle.nullDevice
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func findUpstreamAgentSocket(preferred: String?) -> String? {
        let candidates: [String?] = [
            preferred,
            ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
            launchctlSSHAuthSock()
        ]
        for cand in candidates {
            guard let path = cand?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { continue }
            if LocalSocketHelper.isUnixSocketConnectable(path) {
                return path
            }
        }
        return nil
    }

    private static func launchctlSSHAuthSock() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["getenv", "SSH_AUTH_SOCK"]
        proc.standardInput = FileHandle.nullDevice
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let val = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return val.isEmpty ? nil : val
    }

    private static func startIsolatedAgent(socketPath: String, identityFiles: [String]) -> (Process, Int)? {
        let existingKeys = identityFiles.filter { !$0.hasSuffix(".pub") && FileManager.default.fileExists(atPath: $0) }
        guard !existingKeys.isEmpty else { return nil }

        unlink(socketPath)
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", socketPath]
        agent.standardInput = FileHandle.nullDevice
        agent.standardOutput = FileHandle.nullDevice
        agent.standardError = FileHandle.nullDevice
        do {
            try agent.run()
        } catch {
            return nil
        }

        // Wait up to 1.2s for socket to bind
        var ready = false
        for _ in 0..<24 {
            if !agent.isRunning { break }
            if LocalSocketHelper.isUnixSocketConnectable(socketPath) {
                ready = true
                break
            }
            usleep(50_000)
        }
        guard ready else {
            if agent.isRunning { agent.terminate() }
            unlink(socketPath)
            return nil
        }

        var loaded = 0
        for keyPath in existingKeys {
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
            add.arguments = [keyPath]
            var env = ProcessInfo.processInfo.environment
            env["SSH_AUTH_SOCK"] = socketPath
            env["SSH_ASKPASS"] = "/usr/bin/false"
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env.removeValue(forKey: "DISPLAY")
            add.environment = env
            add.standardInput = FileHandle.nullDevice
            add.standardOutput = FileHandle.nullDevice
            add.standardError = FileHandle.nullDevice
            if (try? add.run()) != nil {
                add.waitUntilExit()
                if add.terminationStatus == 0 {
                    loaded += 1
                }
            }
        }

        if loaded == 0 {
            if agent.isRunning { agent.terminate() }
            unlink(socketPath)
            return nil
        }
        return (agent, loaded)
    }

    private static func expandTilde(_ path: String) -> String {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser.path + String(path.dropFirst())
        }
        return path
    }
}
