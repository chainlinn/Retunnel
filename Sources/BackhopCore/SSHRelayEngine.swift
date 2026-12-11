import Foundation
import Darwin

public enum RelayErrorClassifier {
    public static func classify(stderr: String, fallback: String = "反向通道建立失败") -> String {
        let raw = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = raw.lowercased()
        if low.contains("remote port forwarding failed") || low.contains("administratively prohibited") || low.contains("forwarding is disabled") {
            return "远端 sshd 禁用了反向端口转发（AllowTcpForwarding）"
        }
        if low.contains("permission denied") || low.contains("no more authentication methods") {
            return "SSH 认证失败，请确认 ssh-agent 已加载密钥且支持免交互登录"
        }
        if low.contains("host key verification failed") {
            return "主机指纹未信任，请先在终端手动 ssh 登录一次确认指纹"
        }
        if low.contains("could not resolve hostname") || low.contains("nodename nor servname") {
            return "无法解析主机地址，请检查网络或 ~/.ssh/config"
        }
        if low.contains("timed out") {
            return "SSH 连接超时，请检查网络或跳板机状态"
        }
        if low.contains("connection refused") {
            return "目标拒绝连接（请确认 sshd 正在运行）"
        }
        if low.contains("address already in use") {
            return "端口已被占用，请重试"
        }
        if let first = raw.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            return String(first.prefix(96))
        }
        return fallback
    }

    public static func parseAllocatedRemotePort(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"Allocated port (\d+) for remote forward"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let portRange = Range(match.range(at: 1), in: text),
              let port = Int(text[portRange]),
              port > 0, port <= 65535 else {
            return nil
        }
        return port
    }
}

public enum LoopbackPortHelper {
    public static func allocateFreeLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "Backhop", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法申请本机临时端口"])
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            throw NSError(domain: "Backhop", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法绑定本机回环端口"])
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard nameRes == 0 else {
            throw NSError(domain: "Backhop", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取分配端口"])
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    public static func isLoopbackPortOpen(_ port: Int, timeoutMs: Int32 = 250) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRes > 0 else { return false }

        var soErr: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) == 0 {
            return soErr == 0
        }
        return false
    }
}

private final class ActiveProcessGroup: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var cancelled = false

    func register(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        processes.append(proc)
        return true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func terminateAll() {
        lock.lock()
        cancelled = true
        let list = processes
        processes.removeAll()
        lock.unlock()

        for p in list {
            if p.isRunning {
                p.terminate()
            }
        }
        // Brief grace window, then force SIGKILL if ssh hung on teardown
        let deadline = Date().addingTimeInterval(0.35)
        for p in list {
            while p.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
            }
        }
    }
}

private final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""

    func append(_ data: Data) -> String {
        guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return snapshot() }
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        if buffer.count > 16_384 {
            buffer = String(buffer.suffix(12_000))
        }
        return buffer
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }
}

@MainActor
public final class BackhopController: ObservableObject {
    @Published public private(set) var topology: SSHTopology
    @Published public private(set) var links: [RelayLink] = []
    @Published public private(set) var probeStates: [String: NodeProbeState] = [:]
    @Published public private(set) var now: Date = Date()
    @Published public var lastNotice: String?

    private var groups: [String: ActiveProcessGroup] = [:]
    private var ticker: Timer?
    private let configURL: URL

    public init(configURL: URL = SSHConfigParser.defaultConfigURL) {
        self.configURL = configURL
        self.topology = SSHConfigParser.loadTopology(from: configURL)
        startTicker()
    }

    public var activeLinks: [RelayLink] {
        links.filter { $0.state.isLive }
    }

    public var shortestRemaining: (count: Int, text: String, low: Bool)? {
        let live = activeLinks
        guard !live.isEmpty else { return nil }
        guard let soonest = live.min(by: { $0.expiresAt < $1.expiresAt }) else { return nil }
        return (live.count, soonest.formattedRemaining(at: now), soonest.isLowTTL(at: now))
    }

    public func reloadConfig() {
        topology = SSHConfigParser.loadTopology(from: configURL)
    }

    private func startTicker() {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func tick() {
        now = Date()
        for link in links where link.state.isLive {
            if link.expiresAt <= now {
                disconnect(linkId: link.id)
                lastNotice = "\(link.consumerName) ⇢ \(link.providerName) 已到期自动断开"
            }
        }
    }

    /// Create a zero-intrusion reverse SSH relay so `consumer` can SSH directly into `provider`.
    public func createRelay(consumerId: String, providerId: String, ttl: RelayTTL) {
        guard consumerId != providerId else {
            lastNotice = "不能把节点连向自己"
            return
        }
        guard let consumer = topology.node(id: consumerId),
              let provider = topology.node(id: providerId) else {
            lastNotice = "节点不存在，请刷新 ~/.ssh/config"
            return
        }
        guard !consumer.isLocal else {
            lastNotice = "本机已可直接正向 ssh \(provider.alias)，无需反向借道"
            return
        }
        if links.contains(where: { $0.consumerId == consumerId && $0.providerId == providerId && $0.state.isLive }) {
            lastNotice = "\(consumer.displayName) ⇢ \(provider.displayName) 已有生效中的反向通道"
            return
        }

        // Remove any prior failed link for the same pair before retrying
        links.removeAll { $0.consumerId == consumerId && $0.providerId == providerId && !$0.state.isLive }

        let linkId = String(UUID().uuidString.prefix(8)).lowercased()
        let expires = Date().addingTimeInterval(ttl.seconds)
        let link = RelayLink(
            id: linkId,
            consumerId: consumer.id,
            consumerName: consumer.displayName,
            providerId: provider.id,
            providerName: provider.displayName,
            providerUser: provider.effectiveUser,
            providerPort: provider.port,
            expiresAt: expires,
            state: .connecting(stage: provider.isLocal ? "正在开启本机回环隧道…" : "正在桥接 \(provider.displayName)…")
        )
        links.insert(link, at: 0)

        let group = ActiveProcessGroup()
        groups[linkId] = group

        Task.detached(priority: .userInitiated) { [weak self] in
            await Self.runRelaySetup(
                controller: self,
                linkId: linkId,
                consumer: consumer,
                provider: provider,
                group: group
            )
        }
    }

    public func extend(linkId: String, by seconds: TimeInterval = 1800) {
        guard let idx = links.firstIndex(where: { $0.id == linkId }), links[idx].state.isLive else { return }
        links[idx].expiresAt = max(Date(), links[idx].expiresAt).addingTimeInterval(seconds)
        lastNotice = "已为 \(links[idx].consumerName) ⇢ \(links[idx].providerName) 续期 30 分钟"
    }

    public func disconnect(linkId: String) {
        if let group = groups.removeValue(forKey: linkId) {
            DispatchQueue.global(qos: .userInitiated).async {
                group.terminateAll()
            }
        }
        links.removeAll { $0.id == linkId }
    }

    public func dismissFailed(linkId: String) {
        links.removeAll { $0.id == linkId && !$0.state.isLive }
    }

    public func killAll() {
        let allGroups = Array(groups.values)
        groups.removeAll()
        links.removeAll()
        for g in allGroups {
            g.terminateAll()
        }
    }

    public func probeAllNodes() {
        let targets = topology.nodes.filter { !$0.isLocal }
        for n in targets {
            probeStates[n.id] = .probing
        }
        Task.detached(priority: .utility) { [weak self] in
            await withTaskGroup(of: (String, NodeProbeState).self) { tg in
                for node in targets {
                    tg.addTask {
                        let res = Self.probeSingleNode(alias: node.alias)
                        return (node.id, res)
                    }
                }
                for await (id, state) in tg {
                    await MainActor.run { [weak self] in
                        self?.probeStates[id] = state
                    }
                }
            }
        }
    }

    // MARK: - Pure OpenSSH Worker (Nonisolated)

    private nonisolated static func baseSSHArgs() -> [String] {
        [
            "-N",
            "-T",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=3",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "StrictHostKeyChecking=accept-new"
        ]
    }

    private nonisolated static func probeSingleNode(alias: String) -> NodeProbeState {
        let start = Date()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=4",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "NumberOfPasswordPrompts=0",
            alias,
            "exit 0"
        ]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                let rtt = max(1, Int(Date().timeIntervalSince(start) * 1000))
                return .reachable(rttMs: rtt)
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            return .unreachable(RelayErrorClassifier.classify(stderr: errText, fallback: "无法连通"))
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    private nonisolated static func runRelaySetup(
        controller: BackhopController?,
        linkId: String,
        consumer: SSHNode,
        provider: SSHNode,
        group: ActiveProcessGroup
    ) async {
        func fail(_ message: String) async {
            group.terminateAll()
            await MainActor.run { [weak controller] in
                guard let controller else { return }
                controller.groups.removeValue(forKey: linkId)
                if let idx = controller.links.firstIndex(where: { $0.id == linkId }) {
                    controller.links[idx].state = .failed(message)
                }
            }
        }

        let targetLocalPort: Int

        if provider.isLocal {
            guard LoopbackPortHelper.isLoopbackPortOpen(22, timeoutMs: 300) else {
                await fail("本机尚未开启「远程登录 (SSH)」，请在 系统设置 → 通用 → 共享 → 远程登录 打开")
                return
            }
            targetLocalPort = 22
        } else {
            // Leg 1: Pull provider's SSHD onto a private loopback port on This Mac
            let bridgePort: Int
            do {
                bridgePort = try LoopbackPortHelper.allocateFreeLoopbackPort()
            } catch {
                await fail(error.localizedDescription)
                return
            }

            let leg1 = Process()
            leg1.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            leg1.arguments = baseSSHArgs() + [
                "-L", "127.0.0.1:\(bridgePort):127.0.0.1:\(provider.port)",
                provider.alias
            ]
            let leg1ErrPipe = Pipe()
            let leg1Collector = StderrCollector()
            leg1.standardOutput = FileHandle.nullDevice
            leg1.standardError = leg1ErrPipe
            leg1ErrPipe.fileHandleForReading.readabilityHandler = { fh in
                let d = fh.availableData
                if d.isEmpty {
                    fh.readabilityHandler = nil
                    return
                }
                _ = leg1Collector.append(d)
            }

            leg1.terminationHandler = { [weak controller] _ in
                leg1ErrPipe.fileHandleForReading.readabilityHandler = nil
                guard !group.isCancelled else { return }
                let msg = RelayErrorClassifier.classify(stderr: leg1Collector.snapshot(), fallback: "\(provider.displayName) 桥接中断")
                Task { @MainActor in
                    guard let controller else { return }
                    if let g = controller.groups.removeValue(forKey: linkId) {
                        DispatchQueue.global().async { g.terminateAll() }
                    }
                    if let idx = controller.links.firstIndex(where: { $0.id == linkId }), controller.links[idx].state.isLive {
                        controller.links[idx].state = .failed(msg)
                    }
                }
            }

            do {
                try leg1.run()
            } catch {
                await fail("无法启动到 \(provider.displayName) 的 SSH：\(error.localizedDescription)")
                return
            }
            guard group.register(leg1) else {
                leg1.terminate()
                return
            }

            // Wait up to 11s for Leg 1 loopback forward to open
            let deadline = Date().addingTimeInterval(11.0)
            var ready = false
            while Date() < deadline {
                if group.isCancelled { return }
                if !leg1.isRunning {
                    await fail(RelayErrorClassifier.classify(stderr: leg1Collector.snapshot(), fallback: "连接 \(provider.displayName) 失败"))
                    return
                }
                if LoopbackPortHelper.isLoopbackPortOpen(bridgePort, timeoutMs: 180) {
                    ready = true
                    break
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            guard ready else {
                await fail("连接 \(provider.displayName) 超时，请检查网络或认证状态")
                return
            }
            targetLocalPort = bridgePort
            await MainActor.run { [weak controller] in
                guard let controller else { return }
                if let idx = controller.links.firstIndex(where: { $0.id == linkId }) {
                    controller.links[idx].localBridgePort = bridgePort
                    controller.links[idx].state = .connecting(stage: "正在向 \(consumer.displayName) 投射反向端口…")
                }
            }
        }

        // Leg 2 (or sole leg for This Mac): Open ephemeral `-R 127.0.0.1:0:...` on consumer
        let leg2 = Process()
        leg2.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        leg2.arguments = baseSSHArgs() + [
            "-R", "127.0.0.1:0:127.0.0.1:\(targetLocalPort)",
            consumer.alias
        ]
        let leg2ErrPipe = Pipe()
        let leg2Collector = StderrCollector()
        leg2.standardOutput = FileHandle.nullDevice
        leg2.standardError = leg2ErrPipe
        leg2ErrPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if d.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            _ = leg2Collector.append(d)
        }

        leg2.terminationHandler = { [weak controller] _ in
            leg2ErrPipe.fileHandleForReading.readabilityHandler = nil
            guard !group.isCancelled else { return }
            let msg = RelayErrorClassifier.classify(stderr: leg2Collector.snapshot(), fallback: "\(consumer.displayName) 反向隧道已断开")
            Task { @MainActor in
                guard let controller else { return }
                if let g = controller.groups.removeValue(forKey: linkId) {
                    DispatchQueue.global().async { g.terminateAll() }
                }
                if let idx = controller.links.firstIndex(where: { $0.id == linkId }), controller.links[idx].state.isLive {
                    controller.links[idx].state = .failed(msg)
                }
            }
        }

        do {
            try leg2.run()
        } catch {
            await fail("无法启动到 \(consumer.displayName) 的 SSH：\(error.localizedDescription)")
            return
        }
        guard group.register(leg2) else {
            leg2.terminate()
            return
        }

        // Wait up to 12s for OpenSSH to emit `Allocated port <N> for remote forward`
        let deadline = Date().addingTimeInterval(12.0)
        var allocatedPort: Int?
        while Date() < deadline {
            if group.isCancelled { return }
            if let p = RelayErrorClassifier.parseAllocatedRemotePort(from: leg2Collector.snapshot()) {
                allocatedPort = p
                break
            }
            if !leg2.isRunning {
                await fail(RelayErrorClassifier.classify(stderr: leg2Collector.snapshot(), fallback: "在 \(consumer.displayName) 开启反向端口失败"))
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        guard let remotePort = allocatedPort else {
            await fail(RelayErrorClassifier.classify(stderr: leg2Collector.snapshot(), fallback: "等待 \(consumer.displayName) 分配反向端口超时"))
            return
        }

        await MainActor.run { [weak controller] in
            guard let controller else { return }
            guard let idx = controller.links.firstIndex(where: { $0.id == linkId }), !group.isCancelled else { return }
            controller.links[idx].remotePort = remotePort
            controller.links[idx].state = .active
            if let cmd = controller.links[idx].sshCommand {
                controller.lastNotice = "已连通并复制：\(cmd)"
            }
        }
    }
}
