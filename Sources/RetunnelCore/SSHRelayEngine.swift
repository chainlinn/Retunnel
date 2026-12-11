import AppKit
import Darwin
import Foundation

public enum RelayErrorClassifier {
    public static func classify(stderr: String, fallback: String? = nil) -> String {
        let resolvedFallback = fallback ?? L10n.tr("反向通道建立失败", "Failed to establish reverse tunnel")
        let raw = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = raw.lowercased()
        if low.contains("remote port forwarding failed") || low.contains("forwarding is disabled") {
            return L10n.tr("远端拒绝开启反向端口转发（可能受 sshd AllowTcpForwarding/PermitListen 限制）", "Remote host refused reverse port forwarding (check sshd AllowTcpForwarding / PermitListen)")
        }
        if low.contains("administratively prohibited") {
            return L10n.tr("转发被远端策略拒绝（AllowTcpForwarding / PermitOpen）", "Forwarding rejected by remote sshd policy (AllowTcpForwarding / PermitOpen)")
        }
        if low.contains("permission denied") || low.contains("no more authentication methods") {
            return L10n.tr("SSH 认证失败，请确认 ssh-agent 已加载密钥且支持免交互登录", "SSH authentication failed — verify ssh-agent keys and non-interactive login")
        }
        if low.contains("host key verification failed") {
            return L10n.tr("主机指纹未信任，请先在终端手动 ssh 登录一次确认指纹", "Host key verification failed — run ssh once in Terminal to trust this host key")
        }
        if low.contains("could not resolve hostname") || low.contains("nodename nor servname") {
            return L10n.tr("无法解析主机地址，请检查网络或 ~/.ssh/config", "Could not resolve hostname — check network or ~/.ssh/config")
        }
        if low.contains("timed out") {
            return L10n.tr("SSH 连接超时，请检查网络或跳板机状态", "SSH connection timed out — check network or jump host")
        }
        if low.contains("connection refused") {
            return L10n.tr("目标拒绝连接（请确认 sshd 正在运行）", "Connection refused — verify sshd is running on target")
        }
        if low.contains("address already in use") {
            return L10n.tr("端口或本地桥接 Socket 已被占用，请重试", "Port or local bridge socket already in use; please retry")
        }
        let meaningful = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("warning:") }
        if let last = meaningful.last {
            return String(last.prefix(100))
        }
        if let first = raw.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            return String(first.prefix(100))
        }
        return resolvedFallback
    }

    public static func parseAllocatedRemotePort(from text: String, expectedTarget: String? = nil) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"^Allocated port (\d+) for remote forward to (.+)$"#) else {
            return nil
        }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3,
                  let portRange = Range(match.range(at: 1), in: line),
                  let targetRange = Range(match.range(at: 2), in: line),
                  let port = Int(line[portRange]),
                  port > 0, port <= 65535 else {
                continue
            }
            if let expected = expectedTarget, !expected.isEmpty {
                let targetText = String(line[targetRange]).trimmingCharacters(in: .whitespaces)
                if !targetText.contains(expected) {
                    continue
                }
            }
            return port
        }
        return nil
    }
}

public enum LocalSocketHelper {
    public static func bridgeSocketDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("rt-\(getuid())", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        return dir
    }

    public static func makeBridgeSocketPath(linkId: String) throws -> String {
        let dir = try bridgeSocketDirectory()
        let short = String(linkId.prefix(12))
        let path = dir.appendingPathComponent("b-\(short).sock").path
        unlink(path)
        return path
    }

    public static func removeSocket(at path: String?) {
        guard let path, !path.isEmpty else { return }
        unlink(path)
    }

    public static func isUnixSocketConnectable(_ path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < maxLen else { return false }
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
        return res == 0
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
    let token = UUID()
    private let lock = NSLock()
    private var processes: [Process] = []
    private var localSockets: [String] = []
    private var agentProxy: ScopedSSHAgentProxy?
    private var remoteCleanupTarget: (consumerTargetArgs: [String], remoteSocketPath: String)?
    private var cancelled = false

    func addLocalSocket(_ path: String) {
        lock.lock()
        localSockets.append(path)
        let isAlreadyCancelled = cancelled
        lock.unlock()
        if isAlreadyCancelled {
            LocalSocketHelper.removeSocket(at: path)
        }
    }

    func setAgentProxy(_ proxy: ScopedSSHAgentProxy, isolatedProcess: Process?, isolatedSocket: String?) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            proxy.stop()
            if let p = isolatedProcess, p.isRunning { p.terminate() }
            LocalSocketHelper.removeSocket(at: isolatedSocket)
            return false
        }
        agentProxy = proxy
        if let p = isolatedProcess {
            processes.append(p)
        }
        if let s = isolatedSocket {
            localSockets.append(s)
        }
        lock.unlock()
        return true
    }

    func clearAgentProxy() {
        lock.lock()
        let proxy = agentProxy
        agentProxy = nil
        remoteCleanupTarget = nil
        lock.unlock()
        proxy?.stop()
    }

    func setRemoteAgentCleanup(consumerTargetArgs: [String], remoteSocketPath: String) {
        lock.lock()
        remoteCleanupTarget = (consumerTargetArgs, remoteSocketPath)
        lock.unlock()
    }

    /// Atomically checks cancellation before launching so no child can escape teardown.
    func launchAndRegister(_ proc: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        try proc.run()
        processes.append(proc)
        return true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func terminateAndWait(graceSeconds: Double = 0.4, cleanupRemoteSocket: Bool = true) {
        lock.lock()
        cancelled = true
        let list = processes
        let socks = localSockets
        let proxy = agentProxy
        let remoteCleanup = remoteCleanupTarget
        localSockets.removeAll()
        agentProxy = nil
        remoteCleanupTarget = nil
        lock.unlock()

        // Immediately stop accepting or signing on the agent filter socket
        proxy?.stop()

        for p in list where p.isRunning {
            p.terminate()
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(graceSeconds))
        for p in list {
            while p.isRunning && ContinuousClock.now < deadline {
                usleep(20_000)
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                let killDeadline = ContinuousClock.now.advanced(by: .milliseconds(250))
                while p.isRunning && ContinuousClock.now < killDeadline {
                    usleep(15_000)
                }
            }
        }
        for s in socks {
            LocalSocketHelper.removeSocket(at: s)
        }

        lock.lock()
        processes.removeAll()
        lock.unlock()

        // Best-effort cleanup of the inert remote socket file on consumer (never blocks app quit)
        if cleanupRemoteSocket, let target = remoteCleanup {
            Self.cleanupRemoteSocketBestEffort(consumerTargetArgs: target.consumerTargetArgs, remoteSocketPath: target.remoteSocketPath)
        }
    }

    private static func cleanupRemoteSocketBestEffort(consumerTargetArgs: [String], remoteSocketPath: String) {
        guard !consumerTargetArgs.isEmpty, remoteSocketPath.hasPrefix("/tmp/rt-a-") else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=2",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "Tunnel=no",
            "-o", "ForkAfterAuthentication=no"
        ] + consumerTargetArgs + [
            "rm -f \(remoteSocketPath)"
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while proc.isRunning && ContinuousClock.now < limit {
            usleep(40_000)
        }
        if proc.isRunning {
            proc.terminate()
        }
    }
}

/// Raw-byte collector so split UTF-8 multibyte sequences never drop diagnostic lines.
private final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = Data()

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        raw.append(data)
        if raw.count > 24_576 {
            raw = Data(raw.suffix(16_384))
        }
    }

    func snapshot() -> String {
        lock.lock()
        let copy = raw
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}

public struct MenuBarSummary: Equatable, Sendable {
    public let count: Int
    public let shortestText: String
    public let isLow: Bool
}

@MainActor
public final class RetunnelController: ObservableObject {
    @Published public private(set) var topology: SSHTopology
    @Published public private(set) var nodeIdentities: [String: HostIdentity] = [:]
    @Published public private(set) var ghostHosts: [DiscoveredGhostHost] = []
    @Published public private(set) var ghostStates: [String: GhostActivationState] = [:]
    @Published public private(set) var isDiscovering: Bool = false
    @Published public private(set) var links: [RelayLink] = []
    @Published public private(set) var probeStates: [String: NodeProbeState] = [:]
    @Published public private(set) var menuBarSummary: MenuBarSummary?
    @Published public private(set) var displayTick: Int = 0
    @Published public private(set) var isProbing: Bool = false
    @Published public var lastNotice: String?

    public let localIdentity: LocalMachineIdentity
    private var baseTopology: SSHTopology
    private var activatedRecords: [String: (node: SSHNode, ghost: DiscoveredGhostHost)] = [:]
    private var dismissedGhostIds = Set<String>()
    private var activeGroups: [String: ActiveProcessGroup] = [:]
    private var stoppingGroups: [UUID: ActiveProcessGroup] = [:]
    private var activeProbeGroup: ActiveProcessGroup?
    private var activeDiscoveryGroup: ActiveProcessGroup?
    private var probeGeneration: Int = 0
    private var discoveryGeneration: Int = 0
    private var noticeGeneration: Int = 0
    private var ticker: Timer?
    private var wakeObserver: NSObjectProtocol?
    private let configURL: URL

    public init(configURL: URL = SSHConfigParser.defaultConfigURL) {
        self.configURL = configURL
        self.localIdentity = LocalMachineIdentity.current()
        let initial = SSHConfigParser.loadTopology(from: configURL)
        self.baseTopology = initial
        self.topology = initial
        self.seedIdentities(for: initial)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enforceDeadlinesAndRefreshSummary()
            }
        }
    }

    deinit {
        ticker?.invalidate()
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    public var activeLinks: [RelayLink] {
        links.filter { $0.state.isLive }
    }

    public func showNotice(_ message: String, autoDismissAfter seconds: Double = 4.0) {
        noticeGeneration &+= 1
        let gen = noticeGeneration
        lastNotice = message
        guard seconds > 0 else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, self.noticeGeneration == gen else { return }
            self.lastNotice = nil
        }
    }

    public func clearNotice() {
        noticeGeneration &+= 1
        lastNotice = nil
    }

    /// Opens macOS Terminal connected straight into `consumer` with the ready-to-paste reverse SSH command displayed
    /// and copied to the clipboard. Uses a self-deleting 0700 `.command` helper so zero Automation permissions are required.
    public func openConsumerTerminal(for link: RelayLink) {
        guard let consumer = topology.node(id: link.consumerId), !consumer.isLocal, !consumer.alias.hasPrefix("-") else {
            return
        }
        guard let cmd = link.sshCommand else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)

        func shQuote(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        do {
            let dir = try LocalSocketHelper.bridgeSocketDirectory()
            let short = String(UUID().uuidString.prefix(8)).lowercased()
            let scriptURL = dir.appendingPathComponent("open-\(short).command")
            let execLine = Self.shellSSHCommand(for: consumer)
            let script = """
            #!/usr/bin/env bash
            rm -f "$0"
            clear
            printf '\\033[1;32m✓ \(L10n.tr("Retunnel 已连通", "Retunnel Connected"))\\033[0m  %s → %s\\n' \(shQuote(link.consumerName)) \(shQuote(link.providerName))
            printf '\(L10n.tr("命令已复制到剪贴板，登录 %s 后直接 \\033[1m⌘V 粘贴回车\\033[0m 即可连入 %s：\\n\\n", "Command copied to clipboard. After logging into %s, press \\033[1m⌘V + Return\\033[0m to reach %s:\\n\\n"))' \(shQuote(link.consumerName)) \(shQuote(link.providerName))
            printf '  \\033[1;36m%s\\033[0m\\n\\n' \(shQuote(cmd))
            exec \(execLine)
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            if let termURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.open([scriptURL], withApplicationAt: termURL, configuration: cfg)
            } else {
                NSWorkspace.shared.open(scriptURL)
            }
            showNotice(L10n.tr("已在终端打开 \(link.consumerName)，进入后 ⌘V 粘贴回车即可连入 \(link.providerName)", "Opened \(link.consumerName) in Terminal — press ⌘V + Return to reach \(link.providerName)"), autoDismissAfter: 4.5)
        } catch {
            showNotice(L10n.tr("无法打开终端：\(error.localizedDescription)", "Could not open Terminal: \(error.localizedDescription)"), autoDismissAfter: 4.0)
        }
    }

    /// Opens macOS Terminal directly into any remote node (supports native config, memory ProxyJump, and jump-credential mode).
    public func openNodeTerminal(node: SSHNode) {
        guard !node.isLocal else { return }
        do {
            let dir = try LocalSocketHelper.bridgeSocketDirectory()
            let short = String(UUID().uuidString.prefix(8)).lowercased()
            let scriptURL = dir.appendingPathComponent("node-\(short).command")
            let execLine = Self.shellSSHCommand(for: node)
            let script = """
            #!/usr/bin/env bash
            rm -f "$0"
            clear
            exec \(execLine)
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            if let termURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.open([scriptURL], withApplicationAt: termURL, configuration: cfg)
            } else {
                NSWorkspace.shared.open(scriptURL)
            }
        } catch {
            showNotice(L10n.tr("无法打开终端：\(error.localizedDescription)", "Could not open Terminal: \(error.localizedDescription)"), autoDismissAfter: 4.0)
        }
    }

    private func seedIdentities(for topo: SSHTopology) {
        let knownHosts = SSHHostKeyHelper.loadKnownHostFingerprints()
        var next: [String: HostIdentity] = [:]
        for n in topo.nodes {
            let seeded = SSHHostKeyHelper.seedIdentity(for: n, knownHosts: knownHosts, localIdentity: localIdentity)
            if let existing = nodeIdentities[n.id] {
                next[n.id] = seeded.merged(with: existing)
            } else {
                next[n.id] = seeded
            }
        }
        nodeIdentities = next
    }

    private func mergeProbedIdentity(nodeId: String, hostname: String?, fingerprints: Set<String>) {
        guard hostname != nil || !fingerprints.isEmpty else { return }
        let base = nodeIdentities[nodeId] ?? HostIdentity(
            canonicalHost: topology.node(id: nodeId)?.hostName ?? topology.node(id: nodeId)?.alias,
            port: topology.node(id: nodeId)?.port ?? 22
        )
        let probed = HostIdentity(
            canonicalHost: base.canonicalHost,
            port: base.port,
            remoteHostname: hostname,
            hostKeyFingerprints: fingerprints
        )
        nodeIdentities[nodeId] = base.merged(with: probed)
    }

    /// Returns true if two topology nodes provably represent the same physical machine
    /// (matching SSHD host key SHA-256 fingerprint, canonical `host:port`, or local Mac identity).
    public func areSamePhysicalMachine(_ aId: String, _ bId: String) -> Bool {
        if aId == bId { return true }
        guard let a = topology.node(id: aId), let b = topology.node(id: bId) else { return false }
        let idA = nodeIdentities[aId] ?? HostIdentity(canonicalHost: a.hostName ?? a.alias, port: a.port)
        let idB = nodeIdentities[bId] ?? HostIdentity(canonicalHost: b.hostName ?? b.alias, port: b.port)
        if a.isLocal {
            return localIdentity.matches(alias: b.alias, hostName: b.hostName, fingerprints: idB.hostKeyFingerprints)
        }
        if b.isLocal {
            return localIdentity.matches(alias: a.alias, hostName: a.hostName, fingerprints: idA.hostKeyFingerprints)
        }
        return idA.matchesPhysically(idB)
    }

    public func relayRoutePlan(consumerId: String, providerId: String) -> RelayRoutePlan? {
        TopologyGraph.planRelayRoute(topology: topology, consumerId: consumerId, providerId: providerId)
    }

    private func rebuildEffectiveTopology() {
        var nodes = baseTopology.nodes
        var edges = baseTopology.staticEdges
        var existingIds = Set(nodes.map(\.id))
        var existingEdges = Set(edges.map(\.id))

        for (_, rec) in activatedRecords.sorted(by: { $0.key < $1.key }) {
            let n = rec.node
            if existingIds.insert(n.id).inserted {
                nodes.append(n)
            }
            let edge = SSHStaticEdge(from: rec.ghost.viaNodeId, to: n.id)
            if existingEdges.insert(edge.id).inserted {
                edges.append(edge)
            }
        }
        let nextTopo = SSHTopology(nodes: nodes, staticEdges: edges)
        topology = nextTopo
        seedIdentities(for: nextTopo)
    }

    public func reloadConfig() {
        cancelProbes()
        cancelDiscovery()
        probeStates.removeAll()
        let url = configURL
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = SSHConfigParser.loadTopology(from: url)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.baseTopology = loaded
                // Drop any activated records that are now natively present in ~/.ssh/config
                let nativeAliases = Set(loaded.nodes.map { $0.alias.lowercased() })
                self.activatedRecords = self.activatedRecords.filter { !nativeAliases.contains($0.value.node.alias.lowercased()) }
                self.rebuildEffectiveTopology()
                // Filter ghosts against the refreshed topology
                let existing = Set(self.topology.nodes.map { $0.alias.lowercased() })
                self.ghostHosts.removeAll { existing.contains($0.alias.lowercased()) }
            }
        }
    }

    private func syncTimerState() {
        let needsTimer = links.contains { $0.state.isLive }
        if needsTimer && ticker == nil {
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.enforceDeadlinesAndRefreshSummary()
                }
            }
            t.tolerance = 0.2
            RunLoop.main.add(t, forMode: .common)
            ticker = t
        } else if !needsTimer, let t = ticker {
            t.invalidate()
            ticker = nil
        }
        refreshMenuBarSummaryOnlyIfChanged()
    }

    private func refreshMenuBarSummaryOnlyIfChanged() {
        let nowMono = ContinuousClock.now
        let live = activeLinks
        let next: MenuBarSummary?
        if let soonest = live.min(by: { $0.deadline < $1.deadline }) {
            next = MenuBarSummary(
                count: live.count,
                shortestText: soonest.formattedRemaining(at: nowMono),
                isLow: soonest.isLowTTL(at: nowMono)
            )
        } else {
            next = nil
        }
        if menuBarSummary != next {
            menuBarSummary = next
        }
    }

    public func enforceDeadlinesAndRefreshSummary() {
        let nowMono = ContinuousClock.now
        var expiredIds: [(String, String, String)] = []
        for link in links where link.state.isLive {
            if link.deadline <= nowMono {
                expiredIds.append((link.id, link.consumerName, link.providerName))
            }
        }
        for (id, cName, pName) in expiredIds {
            disconnect(linkId: id)
            showNotice(L10n.tr("\(cName) ⇢ \(pName) 已到期自动断开", "\(cName) ⇢ \(pName) expired and disconnected"), autoDismissAfter: 4.5)
        }
        if !activeLinks.isEmpty {
            displayTick &+= 1
        }
        syncTimerState()
    }

    /// Create a zero-intrusion reverse SSH relay so `consumer` can SSH directly into `provider`.
    /// Returns the created (or existing live) link ID so the UI can keep the guided card focused.
    @discardableResult
    public func createRelay(consumerId: String, providerId: String, ttl: RelayTTL) -> String? {
        guard consumerId != providerId else {
            showNotice(L10n.tr("不能把节点连向自己", "Cannot connect a node to itself"))
            return nil
        }
        guard let consumer = topology.node(id: consumerId),
              let provider = topology.node(id: providerId) else {
            showNotice(L10n.tr("节点不存在，请刷新 ~/.ssh/config", "Node not found — refresh ~/.ssh/config"))
            return nil
        }
        guard !consumer.isLocal else {
            showNotice(L10n.tr("本机已可直接正向 ssh \(provider.alias)，无需反向借道", "This Mac can already ssh \(provider.alias) directly"))
            return nil
        }
        guard !consumer.alias.hasPrefix("-"), (provider.isLocal || !provider.alias.hasPrefix("-")) else {
            showNotice(L10n.tr("SSH 别名格式不合法", "Invalid SSH alias format"))
            return nil
        }
        if areSamePhysicalMachine(consumerId, providerId) {
            showNotice(L10n.tr("\(consumer.displayName) 与 \(provider.displayName) 指向同一台物理设备，无需建隧道", "\(consumer.displayName) and \(provider.displayName) refer to the same physical machine"))
            return nil
        }
        if let existing = links.first(where: { $0.consumerId == consumerId && $0.providerId == providerId && $0.state.isLive }) {
            showNotice(L10n.tr("\(consumer.displayName) ⇢ \(provider.displayName) 已有生效中的反向通道", "Reverse relay \(consumer.displayName) ⇢ \(provider.displayName) is already active"))
            return existing.id
        }

        // Clean prior failed entry for the same pair
        links.removeAll { $0.consumerId == consumerId && $0.providerId == providerId && !$0.state.isLive }

        let linkId = UUID().uuidString.lowercased()
        let nowDate = Date()
        let nowMono = ContinuousClock.now
        let plannedRoute = TopologyGraph.planRelayRoute(topology: topology, consumerId: consumer.id, providerId: provider.id)?.fullPathLabels
            ?? [consumer.displayName, "This Mac", provider.displayName]
        let link = RelayLink(
            id: linkId,
            consumerId: consumer.id,
            consumerName: consumer.displayName,
            providerId: provider.id,
            providerName: provider.displayName,
            providerUser: provider.effectiveUser,
            providerPort: provider.port,
            requestedTTL: ttl,
            routePath: plannedRoute,
            createdAt: nowDate,
            expiresAt: nowDate.addingTimeInterval(ttl.seconds),
            deadline: nowMono.advanced(by: .seconds(ttl.seconds)),
            state: .connecting(stage: provider.isLocal ? L10n.tr("正在开启本机回环隧道…", "Opening local loopback tunnel…") : L10n.tr("正在桥接 \(provider.displayName)…", "Bridging \(provider.displayName)…"))
        )
        links.insert(link, at: 0)

        let group = ActiveProcessGroup()
        activeGroups[linkId] = group
        syncTimerState()

        Task.detached(priority: .userInitiated) { [weak self] in
            await Self.runRelaySetup(
                controller: self,
                linkId: linkId,
                consumer: consumer,
                provider: provider,
                group: group
            )
        }
        return linkId
    }

    public func extend(linkId: String, by seconds: TimeInterval = 1800) {
        guard let idx = links.firstIndex(where: { $0.id == linkId }), links[idx].state == .active else { return }
        let baseMono = max(ContinuousClock.now, links[idx].deadline)
        links[idx].deadline = baseMono.advanced(by: .seconds(seconds))
        links[idx].expiresAt = max(Date(), links[idx].expiresAt).addingTimeInterval(seconds)
        showNotice(L10n.tr("已为 \(links[idx].consumerName) ⇢ \(links[idx].providerName) 续期 30 分钟", "Extended \(links[idx].consumerName) ⇢ \(links[idx].providerName) by 30m"), autoDismissAfter: 3.5)
        refreshMenuBarSummaryOnlyIfChanged()
    }

    public func disconnect(linkId: String) {
        if let idx = links.firstIndex(where: { $0.id == linkId }) {
            links[idx].state = .stopping
        }
        if let group = activeGroups.removeValue(forKey: linkId) {
            let token = group.token
            stoppingGroups[token] = group
            Task.detached(priority: .userInitiated) { [weak self] in
                group.terminateAndWait()
                await MainActor.run { [weak self] in
                    _ = self?.stoppingGroups.removeValue(forKey: token)
                }
            }
        }
        links.removeAll { $0.id == linkId }
        clearNotice()
        syncTimerState()
    }

    public func dismissFailed(linkId: String) {
        links.removeAll { $0.id == linkId && !$0.state.isLive }
        clearNotice()
        syncTimerState()
    }

    public func killAll() {
        cancelProbes()
        let groupsToStop = Array(activeGroups.values) + Array(stoppingGroups.values)
        activeGroups.removeAll()
        links.removeAll()
        clearNotice()
        syncTimerState()
        for g in groupsToStop {
            stoppingGroups[g.token] = g
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            await withTaskGroup(of: Void.self) { tg in
                for g in groupsToStop {
                    tg.addTask { g.terminateAndWait() }
                }
            }
            await MainActor.run { [weak self] in
                for g in groupsToStop {
                    self?.stoppingGroups.removeValue(forKey: g.token)
                }
            }
        }
    }

    /// Bounded async shutdown barrier for `applicationShouldTerminate` (never blocks main actor).
    public func shutdownAllForQuit() async {
        ticker?.invalidate()
        ticker = nil
        cancelProbes()
        cancelDiscovery()
        let all = Array(activeGroups.values) + Array(stoppingGroups.values)
        activeGroups.removeAll()
        links.removeAll()
        menuBarSummary = nil
        await withTaskGroup(of: Void.self) { tg in
            for g in all {
                tg.addTask {
                    g.terminateAndWait(graceSeconds: 0.35, cleanupRemoteSocket: false)
                }
            }
        }
        stoppingGroups.removeAll()
    }

    // MARK: - Bounded, Deadlock-Free Node Probing

    public func cancelProbes() {
        probeGeneration &+= 1
        if let g = activeProbeGroup {
            activeProbeGroup = nil
            stoppingGroups[g.token] = g
            Task.detached(priority: .utility) { [weak self] in
                g.terminateAndWait(graceSeconds: 0.25)
                await MainActor.run { [weak self] in
                    _ = self?.stoppingGroups.removeValue(forKey: g.token)
                }
            }
        }
        isProbing = false
    }

    private struct ProbeResult: Sendable {
        let state: NodeProbeState
        let hostname: String?
        let fingerprints: Set<String>
    }

    public func probeNode(id: String) {
        guard let node = topology.node(id: id), !node.isLocal, !node.alias.hasPrefix("-") else { return }
        probeStates[id] = .probing
        let group = ActiveProcessGroup()
        stoppingGroups[group.token] = group
        Task.detached(priority: .userInitiated) { [weak self] in
            let res = await Self.probeSingleNode(node: node, group: group)
            await MainActor.run { [weak self] in
                guard let self else { return }
                _ = self.stoppingGroups.removeValue(forKey: group.token)
                self.probeStates[id] = res.state
                self.mergeProbedIdentity(nodeId: id, hostname: res.hostname, fingerprints: res.fingerprints)
                switch res.state {
                case .reachable(let ms):
                    let fpHint = self.nodeIdentities[id]?.shortFingerprint.map { " · \($0)" } ?? ""
                    self.showNotice(L10n.tr("\(node.displayName) 在线 · \(ms)ms\(fpHint)", "\(node.displayName) online · \(ms)ms\(fpHint)"), autoDismissAfter: 3.5)
                case .unreachable(let reason):
                    self.showNotice(L10n.tr("\(node.displayName) 不可达：\(reason)", "\(node.displayName) unreachable: \(reason)"), autoDismissAfter: 4.0)
                case .unknown, .probing:
                    break
                }
            }
        }
    }

    /// Runs a bounded, read-only end-to-end check on `consumer` through the active reverse port
    /// to verify that passwordless SSH authentication into `provider` actually succeeds.
    public func verifyRelay(linkId: String) {
        guard let idx = links.firstIndex(where: { $0.id == linkId }),
              links[idx].state == .active,
              let remotePort = links[idx].remotePort,
              let consumer = topology.node(id: links[idx].consumerId) else {
            return
        }
        if case .verifying = links[idx].verificationState { return }
        links[idx].verificationState = .verifying
        let linkSnap = links[idx]
        let group = ActiveProcessGroup()
        stoppingGroups[group.token] = group

        Task.detached(priority: .userInitiated) { [weak self] in
            let start = ContinuousClock.now
            var consumerJumpAgentSock: String?
            if case .activatedJumpCredential(let viaAlias) = consumer.accessMode {
                consumerJumpAgentSock = await Self.bridgeRemoteJumpAgent(
                    viaAlias: viaAlias,
                    linkId: linkId,
                    tag: "v",
                    group: group
                )
            }

            func shQuote(_ s: String) -> String {
                "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }

            let agentPrefix = (linkSnap.remoteAgentSocket?.isEmpty == false)
                ? "SSH_AUTH_SOCK=\(shQuote(linkSnap.remoteAgentSocket!)) "
                : ""
            let innerCmd = "\(agentPrefix)ssh -o BatchMode=yes -o ConnectTimeout=5 -o NumberOfPasswordPrompts=0 -o NoHostAuthenticationForLocalhost=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p \(remotePort) -l \(shQuote(linkSnap.providerUser)) 127.0.0.1 exit 0"

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=6",
                "-o", "ControlMaster=no",
                "-o", "ControlPath=none",
                "-o", "ClearAllForwardings=yes",
                "-o", "Tunnel=no",
                "-o", "ForkAfterAuthentication=no",
                "-o", "NumberOfPasswordPrompts=0"
            ] + Self.sshTargetArgs(for: consumer, jumpAgentSocket: consumerJumpAgentSock) + [
                "/bin/sh -c \(shQuote(innerCmd))"
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            let collector = StderrCollector()
            proc.standardError = errPipe
            errPipe.fileHandleForReading.readabilityHandler = { fh in
                let d = fh.availableData
                if d.isEmpty { fh.readabilityHandler = nil; return }
                collector.append(d)
            }

            var result: RelayVerificationState = .failed(L10n.tr("验证失败", "Verification failed"))
            do {
                if try group.launchAndRegister(proc) {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(9))
                    while proc.isRunning && ContinuousClock.now < deadline {
                        if group.isCancelled { proc.terminate(); break }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if proc.isRunning {
                        proc.terminate()
                        result = .failed(L10n.tr("端到端验证超时", "End-to-end verification timed out"))
                    } else {
                        try? await Task.sleep(nanoseconds: 30_000_000)
                        if proc.terminationStatus == 0 {
                            let dur = start.duration(to: .now)
                            let ms = max(1, Int(Double(dur.components.seconds) * 1000 + Double(dur.components.attoseconds) / 1e15))
                            result = .verified(rttMs: ms)
                        } else {
                            result = .failed(RelayErrorClassifier.classify(stderr: collector.snapshot(), fallback: L10n.tr("端到端免密认证未通过", "Passwordless handshake check failed")))
                        }
                    }
                }
            } catch {
                result = .failed(error.localizedDescription)
            }
            errPipe.fileHandleForReading.readabilityHandler = nil
            group.terminateAndWait(graceSeconds: 0.25, cleanupRemoteSocket: false)
            let finalResult = result

            await MainActor.run { [weak self] in
                guard let self else { return }
                _ = self.stoppingGroups.removeValue(forKey: group.token)
                guard let liveIdx = self.links.firstIndex(where: { $0.id == linkId }) else { return }
                self.links[liveIdx].verificationState = finalResult
                switch finalResult {
                case .verified(let ms):
                    self.showNotice(L10n.tr("端到端验证通过 · \(linkSnap.consumerName) → \(linkSnap.providerName) 免密直通（\(ms)ms）", "Verified end-to-end · \(linkSnap.consumerName) → \(linkSnap.providerName) (\(ms)ms)"), autoDismissAfter: 4.5)
                case .failed(let reason):
                    self.showNotice(L10n.tr("端到端验证失败：\(reason)", "Verification failed: \(reason)"), autoDismissAfter: 4.5)
                case .idle, .verifying:
                    break
                }
            }
        }
    }

    public func probeAllNodes() {
        guard !isProbing else { return }
        let targets = topology.nodes.filter { !$0.isLocal && !$0.alias.hasPrefix("-") }
        guard !targets.isEmpty else { return }

        probeGeneration &+= 1
        let gen = probeGeneration
        isProbing = true
        for n in targets {
            probeStates[n.id] = .probing
        }

        let probeGroup = ActiveProcessGroup()
        activeProbeGroup = probeGroup

        Task.detached(priority: .utility) { [weak self] in
            // Bounded concurrency (max 4 simultaneous probes)
            let maxConcurrent = 4
            var nextIdx = 0
            await withTaskGroup(of: (String, ProbeResult).self) { tg in
                while nextIdx < min(maxConcurrent, targets.count) {
                    let node = targets[nextIdx]
                    nextIdx += 1
                    tg.addTask {
                        let res = await Self.probeSingleNode(node: node, group: probeGroup)
                        return (node.id, res)
                    }
                }
                for await (id, res) in tg {
                    await MainActor.run { [weak self] in
                        guard let self, self.probeGeneration == gen else { return }
                        self.probeStates[id] = res.state
                        self.mergeProbedIdentity(nodeId: id, hostname: res.hostname, fingerprints: res.fingerprints)
                    }
                    if !probeGroup.isCancelled && nextIdx < targets.count {
                        let node = targets[nextIdx]
                        nextIdx += 1
                        tg.addTask {
                            let res = await Self.probeSingleNode(node: node, group: probeGroup)
                            return (node.id, res)
                        }
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.probeGeneration == gen else { return }
                self.isProbing = false
                if self.activeProbeGroup?.token == probeGroup.token {
                    self.activeProbeGroup = nil
                }
                // Automatically follow up with quiet outer-host discovery on reachable hosts
                if !self.isDiscovering {
                    self.discoverOuterHosts(silentIfEmpty: true)
                }
            }
        }
    }

    // MARK: - Outer Relay Host Discovery & Activation

    public func cancelDiscovery() {
        discoveryGeneration &+= 1
        if let g = activeDiscoveryGroup {
            activeDiscoveryGroup = nil
            stoppingGroups[g.token] = g
            Task.detached(priority: .utility) { [weak self] in
                g.terminateAndWait(graceSeconds: 0.25, cleanupRemoteSocket: false)
                await MainActor.run { [weak self] in
                    _ = self?.stoppingGroups.removeValue(forKey: g.token)
                }
            }
        }
        isDiscovering = false
    }

    public func discoverOuterHosts(forNodeId targetNodeId: String? = nil, silentIfEmpty: Bool = false) {
        guard !isDiscovering else { return }
        let candidates = topology.nodes.filter { node in
            guard !node.isLocal, !node.alias.hasPrefix("-") else { return false }
            if let targetNodeId, node.id != targetNodeId { return false }
            if case .activatedJumpCredential = node.accessMode { return false }
            if targetNodeId == nil, case .unreachable = probeStates[node.id] { return false }
            return true
        }
        guard !candidates.isEmpty else {
            if !silentIfEmpty { showNotice(L10n.tr("暂无可扫描的在线主机", "No reachable hosts to scan"), autoDismissAfter: 3.0) }
            return
        }

        discoveryGeneration &+= 1
        let gen = discoveryGeneration
        isDiscovering = true
        let existingSnapshot = topology.nodes
        let identitiesSnapshot = nodeIdentities
        let localIdSnapshot = localIdentity
        let dismissedSnapshot = dismissedGhostIds
        let discGroup = ActiveProcessGroup()
        activeDiscoveryGroup = discGroup

        Task.detached(priority: .utility) { [weak self] in
            let maxConcurrent = 3
            var nextIdx = 0
            var collected: [DiscoveredGhostHost] = []
            var totalFilteredSelf = 0
            var totalFilteredDup = 0
            var totalFilteredMultiHop = 0

            await withTaskGroup(of: DiscoveryOutcome.self) { tg in
                while nextIdx < min(maxConcurrent, candidates.count) {
                    let node = candidates[nextIdx]
                    nextIdx += 1
                    tg.addTask {
                        await Self.fetchOuterHosts(
                            from: node,
                            existingNodes: existingSnapshot,
                            identities: identitiesSnapshot,
                            localIdentity: localIdSnapshot,
                            group: discGroup
                        )
                    }
                }
                for await outcome in tg {
                    collected.append(contentsOf: outcome.hosts)
                    totalFilteredSelf += outcome.filteredSelfCount
                    totalFilteredDup += outcome.filteredDuplicateCount
                    totalFilteredMultiHop += outcome.filteredMultiHopCount
                    if !discGroup.isCancelled && nextIdx < candidates.count {
                        let node = candidates[nextIdx]
                        nextIdx += 1
                        tg.addTask {
                            await Self.fetchOuterHosts(
                                from: node,
                                existingNodes: existingSnapshot,
                                identities: identitiesSnapshot,
                                localIdentity: localIdSnapshot,
                                group: discGroup
                            )
                        }
                    }
                }
            }

            // Deduplicate globally by alias AND canonical host:port (preferring direct Ring-1 parents)
            var seenAliases = Set<String>()
            var seenEndpoints = Set<String>()
            let finalGhosts = collected.filter { ghost in
                guard !dismissedSnapshot.contains(ghost.id) else { return false }
                guard seenAliases.insert(ghost.alias.lowercased()).inserted else { return false }
                if let ep = HostIdentity(canonicalHost: ghost.hostName ?? ghost.alias, port: ghost.port).endpointKey {
                    guard seenEndpoints.insert(ep).inserted else { return false }
                }
                return true
            }
            let filteredTotal = totalFilteredSelf + totalFilteredDup + totalFilteredMultiHop

            await MainActor.run { [weak self] in
                guard let self, self.discoveryGeneration == gen else { return }
                self.isDiscovering = false
                if self.activeDiscoveryGroup?.token == discGroup.token {
                    self.activeDiscoveryGroup = nil
                }
                let liveExisting = Set(self.topology.nodes.map { $0.alias.lowercased() })
                let mergedGhosts: [DiscoveredGhostHost]
                if let targetNodeId {
                    // Replace only the scanned node's ghosts while preserving other jump hubs' ghosts
                    let kept = self.ghostHosts.filter { $0.viaNodeId != targetNodeId }
                    let fresh = finalGhosts.filter { !liveExisting.contains($0.alias.lowercased()) }
                    var seen = Set(kept.map { $0.alias.lowercased() })
                    mergedGhosts = kept + fresh.filter { seen.insert($0.alias.lowercased()).inserted }
                } else {
                    mergedGhosts = finalGhosts.filter { !liveExisting.contains($0.alias.lowercased()) }
                }
                self.ghostHosts = mergedGhosts

                let filterSuffix = filteredTotal > 0 ? L10n.tr("（已自动过滤 \(filteredTotal) 台本机/重复/二跳项）", " (filtered \(filteredTotal) self/dup/2-hop)") : ""
                let newCount = targetNodeId != nil ? finalGhosts.count : self.ghostHosts.count
                if newCount > 0 {
                    self.showNotice(L10n.tr("外围雷达发现 \(newCount) 台 1 跳直连下游\(filterSuffix)", "Discovered \(newCount) 1-hop outer host(s)\(filterSuffix)"), autoDismissAfter: 4.5)
                } else if !silentIfEmpty {
                    self.showNotice(L10n.tr("未发现新的 1 跳直连下游主机\(filterSuffix)", "No new 1-hop outer hosts found\(filterSuffix)"), autoDismissAfter: 3.5)
                }
            }
        }
    }

    public func dismissGhostHost(id: String) {
        dismissedGhostIds.insert(id)
        ghostHosts.removeAll { $0.id == id }
        ghostStates.removeValue(forKey: id)
    }

    public func activateGhostHost(_ ghost: DiscoveredGhostHost, persistToConfig: Bool = false) {
        if case .activating = ghostStates[ghost.id] { return }
        ghostStates[ghost.id] = .activating

        let probeGroup = ActiveProcessGroup()
        stoppingGroups[probeGroup.token] = probeGroup

        Task.detached(priority: .userInitiated) { [weak self] in
            // 1. Try native OpenSSH ProxyJump (-J viaAlias) using Mac's own SSH keys
            let candidateProxyNode = SSHNode(
                id: ghost.alias,
                alias: ghost.alias,
                displayName: ghost.alias,
                hostName: ghost.hostName,
                user: ghost.user,
                port: ghost.port,
                proxyJumpChain: [ghost.viaAlias],
                isLocal: false,
                accessMode: .activatedProxyJump(viaAlias: ghost.viaAlias, persisted: false)
            )
            let directRes = await Self.probeSingleNode(node: candidateProxyNode, group: probeGroup)

            enum ActivationOutcome {
                case proxyJump(rttMs: Int, hostname: String?, fingerprints: Set<String>)
                case jumpCredential(rttMs: Int, hostname: String?, fingerprints: Set<String>)
                case failed(String)
            }

            let outcome: ActivationOutcome
            switch directRes.state {
            case .reachable(let rtt):
                outcome = .proxyJump(rttMs: rtt, hostname: directRes.hostname, fingerprints: directRes.fingerprints)
            case .unreachable(let reason):
                // 2. Fallback: check whether `viaAlias` itself holds the key to reach `ghost.alias`
                let hopRes = await Self.probeViaJumpCredential(viaAlias: ghost.viaAlias, targetAlias: ghost.alias, group: probeGroup)
                if case .reachable(let hopRtt) = hopRes.state {
                    outcome = .jumpCredential(rttMs: hopRtt, hostname: hopRes.hostname, fingerprints: hopRes.fingerprints)
                } else {
                    outcome = .failed(reason)
                }
            case .unknown, .probing:
                outcome = .failed(L10n.tr("探测被取消", "Probe cancelled"))
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                _ = self.stoppingGroups.removeValue(forKey: probeGroup.token)
                switch outcome {
                case .proxyJump(let rtt, let rHost, let rFps):
                    var persisted = false
                    if persistToConfig {
                        do {
                            try RetunnelSSHConfigSync.upsertManagedHost(
                                alias: ghost.alias,
                                hostName: ghost.hostName,
                                user: ghost.user,
                                port: ghost.port,
                                proxyJump: ghost.viaAlias,
                                mainConfigURL: self.configURL
                            )
                            persisted = true
                        } catch {
                            self.showNotice(L10n.tr("已临时激活 \(ghost.alias)，但写入 retunnel.conf 失败：\(error.localizedDescription)", "Activated \(ghost.alias) in memory, but failed to write retunnel.conf: \(error.localizedDescription)"), autoDismissAfter: 4.5)
                        }
                    }
                    let node = SSHNode(
                        id: ghost.alias,
                        alias: ghost.alias,
                        displayName: ghost.alias,
                        hostName: ghost.hostName,
                        user: ghost.user,
                        port: ghost.port,
                        proxyJumpChain: [ghost.viaAlias],
                        isLocal: false,
                        accessMode: .activatedProxyJump(viaAlias: ghost.viaAlias, persisted: persisted)
                    )
                    self.activatedRecords[node.id] = (node: node, ghost: ghost)
                    self.ghostHosts.removeAll { $0.id == ghost.id }
                    self.ghostStates.removeValue(forKey: ghost.id)
                    self.probeStates[node.id] = .reachable(rttMs: rtt)
                    self.rebuildEffectiveTopology()
                    self.mergeProbedIdentity(nodeId: node.id, hostname: rHost, fingerprints: rFps)
                    self.showNotice(
                        persisted
                            ? L10n.tr("已激活 \(ghost.alias) 并同步到 ~/.ssh/retunnel.conf（终端也可直接 ssh \(ghost.alias)）", "Activated \(ghost.alias) & synced to ~/.ssh/retunnel.conf")
                            : L10n.tr("已激活借道机 \(ghost.alias)（经 \(ghost.viaDisplayName) 直通 · \(rtt)ms）", "Activated \(ghost.alias) via \(ghost.viaDisplayName) · \(rtt)ms"),
                        autoDismissAfter: 4.5
                    )

                case .jumpCredential(let rtt, let rHost, let rFps):
                    let node = SSHNode(
                        id: ghost.alias,
                        alias: ghost.alias,
                        displayName: ghost.alias,
                        hostName: ghost.hostName,
                        user: ghost.user,
                        port: ghost.port,
                        proxyJumpChain: [ghost.viaAlias],
                        isLocal: false,
                        accessMode: .activatedJumpCredential(viaAlias: ghost.viaAlias)
                    )
                    self.activatedRecords[node.id] = (node: node, ghost: ghost)
                    self.ghostHosts.removeAll { $0.id == ghost.id }
                    self.ghostStates.removeValue(forKey: ghost.id)
                    self.probeStates[node.id] = .reachable(rttMs: rtt)
                    self.rebuildEffectiveTopology()
                    self.mergeProbedIdentity(nodeId: node.id, hostname: rHost, fingerprints: rFps)
                    self.showNotice(L10n.tr("已通过 \(ghost.viaDisplayName) 跳板凭证激活 \(ghost.alias)（支持双向免密反向 SSH · \(rtt)ms）", "Activated \(ghost.alias) using \(ghost.viaDisplayName)'s agent credentials · \(rtt)ms"), autoDismissAfter: 4.5)

                case .failed(let reason):
                    self.ghostStates[ghost.id] = .failed(reason)
                    self.showNotice(L10n.tr("激活 \(ghost.alias) 失败：\(reason)", "Failed to activate \(ghost.alias): \(reason)"), autoDismissAfter: 4.5)
                }
            }
        }
    }

    public func deactivateNode(id: String) {
        // Disconnect any active relays referencing this node
        let affected = links.filter { $0.consumerId == id || $0.providerId == id }.map(\.id)
        for lid in affected {
            disconnect(linkId: lid)
        }
        guard let rec = activatedRecords.removeValue(forKey: id) else { return }
        if case .activatedProxyJump(_, let persisted) = rec.node.accessMode, persisted {
            try? RetunnelSSHConfigSync.removeManagedHost(alias: rec.node.alias)
        }
        probeStates.removeValue(forKey: id)
        rebuildEffectiveTopology()
        if !ghostHosts.contains(where: { $0.id == rec.ghost.id }) {
            ghostHosts.append(rec.ghost)
        }
        showNotice(L10n.tr("已取消激活 \(rec.node.displayName)，已恢复为外围虚线节点", "Deactivated \(rec.node.displayName)"), autoDismissAfter: 3.5)
    }

    // MARK: - Pure OpenSSH Worker (Nonisolated)

    /// POSIX preamble that discovers a live GUI launchd/XDG ssh-agent on remote macOS/Linux jump hosts
    /// (e.g. macOS Sequoia/Tahoe `/var/run/com.apple.launchd.*/Listeners`) when SSH runs headlessly.
    private nonisolated static let remoteAgentDiscoveryPreamble =
        "if [ -z \"${SSH_AUTH_SOCK:-}\" ] || ! ssh-add -l >/dev/null 2>&1; then " +
        "for _s in /var/run/com.apple.launchd.*/Listeners /private/tmp/com.apple.launchd.*/Listeners \"${XDG_RUNTIME_DIR:-/nonexistent}/ssh-agent.socket\" /tmp/ssh-*/agent.*; do " +
        "if [ -S \"$_s\" ] && SSH_AUTH_SOCK=\"$_s\" ssh-add -l >/dev/null 2>&1; then export SSH_AUTH_SOCK=\"$_s\"; break; fi; " +
        "done; fi"

    private nonisolated static func sshTargetArgs(for node: SSHNode, jumpAgentSocket: String? = nil) -> [String] {
        switch node.accessMode {
        case .nativeConfig:
            return ["--", node.alias]
        case .activatedProxyJump(let viaAlias, let persisted):
            if persisted {
                return ["--", node.alias]
            }
            var args = ["-J", viaAlias, "-p", "\(node.port)"]
            if let u = node.user?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
                args += ["-l", u]
            }
            args += ["--", node.hostName ?? node.alias]
            return args
        case .activatedJumpCredential(let viaAlias):
            var args = ["-J", viaAlias, "-p", "\(node.port)", "-o", "StrictHostKeyChecking=accept-new"]
            if let ja = jumpAgentSocket, !ja.isEmpty {
                args += ["-o", "IdentityAgent=\(ja)"]
            }
            if let u = node.user?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
                args += ["-l", u]
            }
            args += ["--", node.hostName ?? node.alias]
            return args
        }
    }

    private nonisolated static func shellSSHCommand(for node: SSHNode) -> String {
        func q(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        switch node.accessMode {
        case .nativeConfig:
            return "/usr/bin/ssh -- \(q(node.alias))"
        case .activatedProxyJump(let viaAlias, let persisted):
            if persisted {
                return "/usr/bin/ssh -- \(q(node.alias))"
            }
            var parts = ["/usr/bin/ssh", "-J", q(viaAlias), "-p", "\(node.port)"]
            if let u = node.user?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
                parts += ["-l", q(u)]
            }
            parts += ["--", q(node.hostName ?? node.alias)]
            return parts.joined(separator: " ")
        case .activatedJumpCredential(let viaAlias):
            let remoteCmd = "/bin/sh -c \(q("\(remoteAgentDiscoveryPreamble); exec ssh -- \(q(node.alias))"))"
            return "/usr/bin/ssh -t -- \(q(viaAlias)) \(q(remoteCmd))"
        }
    }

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
            "-o", "ForkAfterAuthentication=no",
            "-o", "Tunnel=no",
            "-o", "LogLevel=INFO"
        ]
    }

    /// Zero-intrusion read-only POSIX one-liner piggybacked onto node probes to capture
    /// remote short hostname (`RTID:`) and SSHD public host keys (`RTPUB:`), which we hash
    /// locally in Swift into OpenSSH `SHA256:...` fingerprints (pure SSH `Core ID`).
    private nonisolated static let identityProbeShellCmd =
        "/bin/sh -c 'h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || true); " +
        "[ -n \"$h\" ] && printf \"RTID:%s\\n\" \"$h\"; " +
        "for f in /etc/ssh/ssh_host_ed25519_key.pub /etc/ssh/ssh_host_rsa_key.pub /etc/ssh/ssh_host_ecdsa_key.pub; do " +
        "[ -r \"$f\" ] && while IFS= read -r l; do printf \"RTPUB:%s\\n\" \"$l\"; done < \"$f\"; " +
        "done; true'"

    private nonisolated static func fetchOuterHosts(
        from viaNode: SSHNode,
        existingNodes: [SSHNode],
        identities: [String: HostIdentity],
        localIdentity: LocalMachineIdentity,
        group: ActiveProcessGroup
    ) async -> DiscoveryOutcome {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // Read user's SSH config + config.d (excluding Retunnel-generated retunnel.conf)
        // plus non-hashed known_hosts entries for fingerprint deduplication.
        let remoteScript =
            "cat \"$HOME/.ssh/config\" 2>/dev/null; " +
            "for f in \"$HOME/.ssh/config.d\"/*; do " +
            "b=$(basename \"$f\"); [ -f \"$f\" ] && [ \"$b\" != \"retunnel.conf\" ] && cat \"$f\" 2>/dev/null; " +
            "done; " +
            "printf '\\n__RETUNNEL_KNOWN_HOSTS__\\n'; " +
            "[ -r \"$HOME/.ssh/known_hosts\" ] && head -n 400 \"$HOME/.ssh/known_hosts\" 2>/dev/null; " +
            "true"
        proc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=6",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "Tunnel=no",
            "-o", "ForkAfterAuthentication=no",
            "-o", "NumberOfPasswordPrompts=0"
        ] + sshTargetArgs(for: viaNode) + [
            "/bin/sh -c '\(remoteScript.replacingOccurrences(of: "'", with: "'\\''"))'"
        ]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let outCollector = StderrCollector()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if d.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            outCollector.append(d)
        }

        do {
            let launched = try group.launchAndRegister(proc)
            guard launched else {
                outPipe.fileHandleForReading.readabilityHandler = nil
                return DiscoveryOutcome(hosts: [])
            }
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            return DiscoveryOutcome(hosts: [])
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while proc.isRunning && ContinuousClock.now < deadline {
            if group.isCancelled {
                proc.terminate()
                outPipe.fileHandleForReading.readabilityHandler = nil
                return DiscoveryOutcome(hosts: [])
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if proc.isRunning {
            proc.terminate()
            try? await Task.sleep(nanoseconds: 120_000_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            outPipe.fileHandleForReading.readabilityHandler = nil
            return DiscoveryOutcome(hosts: [])
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        outPipe.fileHandleForReading.readabilityHandler = nil
        guard proc.terminationStatus == 0 else { return DiscoveryOutcome(hosts: []) }

        let rawOutput = outCollector.snapshot()
        guard !rawOutput.isEmpty else { return DiscoveryOutcome(hosts: []) }

        let sentinel = "__RETUNNEL_KNOWN_HOSTS__"
        let configText: String
        let remoteKnownHosts: [String: Set<String>]
        if let range = rawOutput.range(of: sentinel) {
            configText = String(rawOutput[..<range.lowerBound])
            let khText = String(rawOutput[range.upperBound...])
            remoteKnownHosts = SSHHostKeyHelper.parseKnownHosts(khText)
        } else {
            configText = rawOutput
            remoteKnownHosts = [:]
        }

        guard !configText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DiscoveryOutcome(hosts: [])
        }
        return RemoteHostDiscovery.discover(
            configText: configText,
            viaNode: viaNode,
            existingNodes: existingNodes,
            identities: identities,
            localIdentity: localIdentity,
            remoteKnownHosts: remoteKnownHosts
        )
    }

    private nonisolated static func probeViaJumpCredential(
        viaAlias: String,
        targetAlias: String,
        group: ActiveProcessGroup
    ) async -> ProbeResult {
        guard RemoteHostDiscovery.isSafeToken(viaAlias), RemoteHostDiscovery.isSafeToken(targetAlias) else {
            return ProbeResult(state: .unreachable(L10n.tr("主机别名格式不合法", "Invalid host alias")), hostname: nil, fingerprints: [])
        }
        let start = ContinuousClock.now
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let inner = "\(remoteAgentDiscoveryPreamble); exec ssh -o BatchMode=yes -o ConnectTimeout=5 -o NumberOfPasswordPrompts=0 -- \(targetAlias) '\(identityProbeShellCmd.replacingOccurrences(of: "'", with: "'\\''"))'"
        proc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=6",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "Tunnel=no",
            "-o", "ForkAfterAuthentication=no",
            "-o", "NumberOfPasswordPrompts=0",
            "--",
            viaAlias,
            "/bin/sh -c '\(inner.replacingOccurrences(of: "'", with: "'\\''"))'"
        ]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let outCollector = StderrCollector()
        proc.standardOutput = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if d.isEmpty { fh.readabilityHandler = nil; return }
            outCollector.append(d)
        }
        let errPipe = Pipe()
        let collector = StderrCollector()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty { fh.readabilityHandler = nil; return }
            collector.append(data)
        }
        do {
            guard try group.launchAndRegister(proc) else {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                return ProbeResult(state: .unknown, hostname: nil, fingerprints: [])
            }
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ProbeResult(state: .unreachable(error.localizedDescription), hostname: nil, fingerprints: [])
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(9))
        while proc.isRunning && ContinuousClock.now < deadline {
            if group.isCancelled {
                proc.terminate()
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                return ProbeResult(state: .unknown, hostname: nil, fingerprints: [])
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if proc.isRunning {
            proc.terminate()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ProbeResult(state: .unreachable(L10n.tr("二级跳板探测超时", "2-hop probe timed out")), hostname: nil, fingerprints: [])
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        if proc.terminationStatus == 0 {
            let dur = start.duration(to: .now)
            let ms = max(1, Int(Double(dur.components.seconds) * 1000 + Double(dur.components.attoseconds) / 1e15))
            let parsed = SSHHostKeyHelper.parseProbeIdentityOutput(outCollector.snapshot())
            return ProbeResult(state: .reachable(rttMs: ms), hostname: parsed.hostname, fingerprints: parsed.fingerprints)
        }
        return ProbeResult(
            state: .unreachable(RelayErrorClassifier.classify(stderr: collector.snapshot(), fallback: L10n.tr("跳板机无法免密连入目标", "Jump host cannot reach target passwordlessly"))),
            hostname: nil,
            fingerprints: []
        )
    }

    /// Discovers a live ssh-agent socket on `viaAlias` and forwards it to a private local Unix socket
    /// inside `group` so activated jump-credential hosts support full passwordless reverse SSH relays.
    private nonisolated static func bridgeRemoteJumpAgent(
        viaAlias: String,
        linkId: String,
        tag: String,
        group: ActiveProcessGroup
    ) async -> String? {
        guard RemoteHostDiscovery.isSafeToken(viaAlias), !group.isCancelled else { return nil }
        let findProc = Process()
        findProc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let inner = "\(remoteAgentDiscoveryPreamble); printf '%s' \"${SSH_AUTH_SOCK:-}\""
        findProc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "Tunnel=no",
            "-o", "ForkAfterAuthentication=no",
            "--",
            viaAlias,
            "/bin/sh -c '\(inner.replacingOccurrences(of: "'", with: "'\\''"))'"
        ]
        findProc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let outCollector = StderrCollector()
        findProc.standardOutput = outPipe
        findProc.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if d.isEmpty { fh.readabilityHandler = nil; return }
            outCollector.append(d)
        }
        guard (try? group.launchAndRegister(findProc)) == true else {
            outPipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let findDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while findProc.isRunning && ContinuousClock.now < findDeadline {
            if group.isCancelled { findProc.terminate(); outPipe.fileHandleForReading.readabilityHandler = nil; return nil }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if findProc.isRunning { findProc.terminate(); outPipe.fileHandleForReading.readabilityHandler = nil; return nil }
        try? await Task.sleep(nanoseconds: 25_000_000)
        outPipe.fileHandleForReading.readabilityHandler = nil
        let remoteSock = outCollector.snapshot().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remoteSock.isEmpty, remoteSock.hasPrefix("/"), !group.isCancelled else { return nil }

        guard let dir = try? LocalSocketHelper.bridgeSocketDirectory() else { return nil }
        let short = String(linkId.replacingOccurrences(of: "-", with: "").prefix(8))
        let localSock = dir.appendingPathComponent("ja-\(tag)-\(short).sock").path
        unlink(localSock)
        group.addLocalSocket(localSock)

        let fwd = Process()
        fwd.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        fwd.arguments = baseSSHArgs() + [
            "-L", "\(localSock):\(remoteSock)",
            "--",
            viaAlias
        ]
        fwd.standardInput = FileHandle.nullDevice
        fwd.standardOutput = FileHandle.nullDevice
        fwd.standardError = FileHandle.nullDevice
        guard (try? group.launchAndRegister(fwd)) == true else { return nil }

        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < readyDeadline {
            if group.isCancelled || !fwd.isRunning { return nil }
            if LocalSocketHelper.isUnixSocketConnectable(localSock) {
                return localSock
            }
            try? await Task.sleep(nanoseconds: 75_000_000)
        }
        return nil
    }

    private nonisolated static func probeSingleNode(node: SSHNode, group: ActiveProcessGroup) async -> ProbeResult {
        if case .activatedJumpCredential(let viaAlias) = node.accessMode {
            return await probeViaJumpCredential(viaAlias: viaAlias, targetAlias: node.alias, group: group)
        }
        let start = ContinuousClock.now
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=4",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "Tunnel=no",
            "-o", "ForkAfterAuthentication=no",
            "-o", "NumberOfPasswordPrompts=0"
        ] + sshTargetArgs(for: node) + [
            identityProbeShellCmd
        ]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let outCollector = StderrCollector()
        proc.standardOutput = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            outCollector.append(data)
        }
        let errPipe = Pipe()
        let collector = StderrCollector()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            collector.append(data)
        }

        do {
            let launched = try group.launchAndRegister(proc)
            guard launched else {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                return ProbeResult(state: .unknown, hostname: nil, fingerprints: [])
            }
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ProbeResult(state: .unreachable(error.localizedDescription), hostname: nil, fingerprints: [])
        }

        // Whole-operation deadline (6s) with concurrent stdout/stderr drain (never deadlocks)
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while proc.isRunning && ContinuousClock.now < deadline {
            if group.isCancelled {
                proc.terminate()
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                return ProbeResult(state: .unknown, hostname: nil, fingerprints: [])
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if proc.isRunning {
            proc.terminate()
            try? await Task.sleep(nanoseconds: 150_000_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ProbeResult(state: .unreachable(L10n.tr("连接超时", "Connection timed out")), hostname: nil, fingerprints: [])
        }

        // Brief drain window for trailing bytes
        try? await Task.sleep(nanoseconds: 30_000_000)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        if proc.terminationStatus == 0 {
            let dur = start.duration(to: .now)
            let ms = max(1, Int(Double(dur.components.seconds) * 1000 + Double(dur.components.attoseconds) / 1e15))
            let parsed = SSHHostKeyHelper.parseProbeIdentityOutput(outCollector.snapshot())
            return ProbeResult(state: .reachable(rttMs: ms), hostname: parsed.hostname, fingerprints: parsed.fingerprints)
        }
        return ProbeResult(
            state: .unreachable(RelayErrorClassifier.classify(stderr: collector.snapshot(), fallback: L10n.tr("无法连通", "Unreachable"))),
            hostname: nil,
            fingerprints: []
        )
    }

    private nonisolated static func runRelaySetup(
        controller: RetunnelController?,
        linkId: String,
        consumer: SSHNode,
        provider: SSHNode,
        group: ActiveProcessGroup
    ) async {
        func fail(_ message: String) async {
            group.terminateAndWait(graceSeconds: 0.3)
            await MainActor.run { [weak controller] in
                guard let controller else { return }
                guard controller.activeGroups[linkId]?.token == group.token else { return }
                controller.activeGroups.removeValue(forKey: linkId)
                if let idx = controller.links.firstIndex(where: { $0.id == linkId }), controller.links[idx].state.isLive {
                    controller.links[idx].state = .failed(message)
                }
                controller.syncTimerState()
            }
        }

        let forwardTargetSpec: String
        let expectedTargetHint: String

        if provider.isLocal {
            guard LocalSocketHelper.isLoopbackPortOpen(22, timeoutMs: 300) else {
                await fail(L10n.tr("本机尚未开启「远程登录 (SSH)」，请在 系统设置 → 通用 → 共享 → 远程登录 打开", "Remote Login (SSH) is off on this Mac — enable it in System Settings → General → Sharing"))
                return
            }
            forwardTargetSpec = "127.0.0.1:22"
            expectedTargetHint = "127.0.0.1:22"
        } else {
            // Leg 1: Pull provider's SSHD onto a private 0700 Unix socket on This Mac
            let sockPath: String
            do {
                sockPath = try LocalSocketHelper.makeBridgeSocketPath(linkId: linkId)
            } catch {
                await fail(error.localizedDescription)
                return
            }
            group.addLocalSocket(sockPath)

            let leg1 = Process()
            leg1.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            if case .activatedJumpCredential(let viaAlias) = provider.accessMode {
                // Pull provider's SSH TCP port straight across `viaAlias` without requiring provider's key on Mac
                leg1.arguments = baseSSHArgs() + [
                    "-L", "\(sockPath):\(provider.hostName ?? provider.alias):\(provider.port)",
                    "--",
                    viaAlias
                ]
            } else {
                leg1.arguments = baseSSHArgs() + [
                    "-L", "\(sockPath):127.0.0.1:\(provider.port)"
                ] + sshTargetArgs(for: provider)
            }
            leg1.standardInput = FileHandle.nullDevice
            leg1.standardOutput = FileHandle.nullDevice
            let leg1ErrPipe = Pipe()
            let leg1Collector = StderrCollector()
            leg1.standardError = leg1ErrPipe
            leg1ErrPipe.fileHandleForReading.readabilityHandler = { fh in
                let d = fh.availableData
                if d.isEmpty {
                    fh.readabilityHandler = nil
                    return
                }
                leg1Collector.append(d)
            }

            leg1.terminationHandler = { [weak controller] _ in
                leg1ErrPipe.fileHandleForReading.readabilityHandler = nil
                guard !group.isCancelled else { return }
                let msg = RelayErrorClassifier.classify(stderr: leg1Collector.snapshot(), fallback: L10n.tr("\(provider.displayName) 桥接中断", "\(provider.displayName) bridge interrupted"))
                Task { @MainActor in
                    guard let controller else { return }
                    guard controller.activeGroups[linkId]?.token == group.token else { return }
                    controller.activeGroups.removeValue(forKey: linkId)
                    controller.stoppingGroups[group.token] = group
                    if let idx = controller.links.firstIndex(where: { $0.id == linkId }), controller.links[idx].state.isLive {
                        controller.links[idx].state = .failed(msg)
                    }
                    controller.syncTimerState()
                    Task.detached(priority: .userInitiated) { [weak controller] in
                        group.terminateAndWait()
                        await MainActor.run { [weak controller] in
                            _ = controller?.stoppingGroups.removeValue(forKey: group.token)
                        }
                    }
                }
            }

            do {
                let launched = try group.launchAndRegister(leg1)
                guard launched else { return }
            } catch {
                await fail(L10n.tr("无法启动到 \(provider.displayName) 的 SSH：\(error.localizedDescription)", "Failed to launch SSH to \(provider.displayName): \(error.localizedDescription)"))
                return
            }

            // Wait up to 11s (monotonic) for private Unix bridge socket to open
            let leg1Deadline = ContinuousClock.now.advanced(by: .seconds(11))
            var ready = false
            while ContinuousClock.now < leg1Deadline {
                if group.isCancelled { return }
                if !leg1.isRunning {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    await fail(RelayErrorClassifier.classify(stderr: leg1Collector.snapshot(), fallback: L10n.tr("连接 \(provider.displayName) 失败", "Failed to connect to \(provider.displayName)")))
                    return
                }
                if LocalSocketHelper.isUnixSocketConnectable(sockPath) {
                    ready = true
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard ready else {
                await fail(L10n.tr("连接 \(provider.displayName) 超时，请检查网络或认证状态", "Timed out connecting to \(provider.displayName)"))
                return
            }
            forwardTargetSpec = sockPath
            expectedTargetHint = sockPath
            await MainActor.run { [weak controller] in
                guard let controller, controller.activeGroups[linkId]?.token == group.token else { return }
                if let idx = controller.links.firstIndex(where: { $0.id == linkId }),
                   case .connecting = controller.links[idx].state {
                    controller.links[idx].localBridgeSocket = sockPath
                    controller.links[idx].state = .connecting(stage: L10n.tr("正在向 \(consumer.displayName) 投射反向端口…", "Opening reverse port on \(consumer.displayName)…"))
                }
            }
        }

        // Guard cancellation between legs before launching Leg 2
        if group.isCancelled { return }

        // If provider or consumer uses a jump host's credentials (keys live in jump host's ssh-agent),
        // bridge the jump host's live agent socket onto Mac for the lifetime of this relay.
        var providerJumpAgentSock: String? = nil
        if case .activatedJumpCredential(let viaAlias) = provider.accessMode {
            providerJumpAgentSock = await bridgeRemoteJumpAgent(viaAlias: viaAlias, linkId: linkId, tag: "p", group: group)
        }
        var consumerJumpAgentSock: String? = nil
        if case .activatedJumpCredential(let viaAlias) = consumer.accessMode {
            if case .activatedJumpCredential(let pVia) = provider.accessMode, pVia == viaAlias, let shared = providerJumpAgentSock {
                consumerJumpAgentSock = shared
            } else {
                consumerJumpAgentSock = await bridgeRemoteJumpAgent(viaAlias: viaAlias, linkId: linkId, tag: "c", group: group)
            }
        }
        if group.isCancelled { return }

        // Prepare scoped read-only SSH Agent filter on Mac so consumer can authenticate passwordlessly
        // without private keys ever leaving this Mac.
        let shortId = String(linkId.replacingOccurrences(of: "-", with: "").prefix(8))
        let remoteAgentCandidate = "/tmp/rt-a-\(shortId).sock"
        var preparedAgent = ScopedAgentResolver.prepare(
            linkId: linkId,
            provider: provider,
            overrideUpstreamAgentSocket: providerJumpAgentSock
        )
        if let prep = preparedAgent {
            let registered = group.setAgentProxy(
                prep.proxy,
                isolatedProcess: prep.isolatedAgentProcess,
                isolatedSocket: prep.isolatedAgentSocketPath
            )
            if !registered { return }
        }

        let resolvedConsumerJumpAgentSock = consumerJumpAgentSock

        // Helper to launch Leg 2 (optionally with reverse Unix socket for scoped agent relay)
        func startLeg2(withAgentProxy proxy: ScopedSSHAgentProxy?) async -> (proc: Process?, port: Int?, stderr: String, streamLocalRejected: Bool) {
            let leg2 = Process()
            leg2.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var args = baseSSHArgs()
            if let proxy {
                args += [
                    "-o", "StreamLocalBindUnlink=yes",
                    "-R", "\(remoteAgentCandidate):\(proxy.localSocketPath)"
                ]
            }
            args += [
                "-R", "127.0.0.1:0:\(forwardTargetSpec)"
            ] + sshTargetArgs(for: consumer, jumpAgentSocket: resolvedConsumerJumpAgentSock)
            leg2.arguments = args
            leg2.standardInput = FileHandle.nullDevice
            leg2.standardOutput = FileHandle.nullDevice
            let leg2ErrPipe = Pipe()
            let leg2Collector = StderrCollector()
            leg2.standardError = leg2ErrPipe
            leg2ErrPipe.fileHandleForReading.readabilityHandler = { fh in
                let d = fh.availableData
                if d.isEmpty {
                    fh.readabilityHandler = nil
                    return
                }
                leg2Collector.append(d)
            }

            leg2.terminationHandler = { [weak controller] _ in
                leg2ErrPipe.fileHandleForReading.readabilityHandler = nil
                guard !group.isCancelled else { return }
                let snap = leg2Collector.snapshot()
                // Ignore early exit if this leg2 failed solely due to StreamLocal rejection (we will retry without agent)
                let low = snap.lowercased()
                if proxy != nil && (low.contains(remoteAgentCandidate.lowercased()) || low.contains("listen path") || low.contains("streamlocal")) {
                    return
                }
                let msg = RelayErrorClassifier.classify(stderr: snap, fallback: L10n.tr("\(consumer.displayName) 反向隧道已断开", "Reverse tunnel on \(consumer.displayName) closed"))
                Task { @MainActor in
                    guard let controller else { return }
                    guard controller.activeGroups[linkId]?.token == group.token else { return }
                    // Only fail if this link is already active (setup-phase exits are handled inline below)
                    guard let idx = controller.links.firstIndex(where: { $0.id == linkId }),
                          controller.links[idx].state == .active else { return }
                    controller.activeGroups.removeValue(forKey: linkId)
                    controller.stoppingGroups[group.token] = group
                    controller.links[idx].state = .failed(msg)
                    controller.syncTimerState()
                    Task.detached(priority: .userInitiated) { [weak controller] in
                        group.terminateAndWait()
                        await MainActor.run { [weak controller] in
                            _ = controller?.stoppingGroups.removeValue(forKey: group.token)
                        }
                    }
                }
            }

            do {
                let launched = try group.launchAndRegister(leg2)
                guard launched else {
                    leg2ErrPipe.fileHandleForReading.readabilityHandler = nil
                    return (nil, nil, "", false)
                }
            } catch {
                leg2ErrPipe.fileHandleForReading.readabilityHandler = nil
                return (nil, nil, L10n.tr("无法启动到 \(consumer.displayName) 的 SSH：\(error.localizedDescription)", "Failed to launch SSH to \(consumer.displayName): \(error.localizedDescription)"), false)
            }

            let leg2Deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < leg2Deadline {
                if group.isCancelled { return (nil, nil, "", false) }
                let snap = leg2Collector.snapshot()
                if !leg2.isRunning {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    let finalSnap = leg2Collector.snapshot()
                    let low = finalSnap.lowercased()
                    let rejected = proxy != nil && (
                        low.contains(remoteAgentCandidate.lowercased()) ||
                        low.contains("listen path") ||
                        low.contains("streamlocal")
                    )
                    return (nil, nil, finalSnap, rejected)
                }
                if let p = RelayErrorClassifier.parseAllocatedRemotePort(from: snap, expectedTarget: expectedTargetHint) {
                    // Brief settle check so ExitOnForwardFailure on the second -R has a moment to surface
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    if !leg2.isRunning {
                        let finalSnap = leg2Collector.snapshot()
                        let low = finalSnap.lowercased()
                        let rejected = proxy != nil && (
                            low.contains(remoteAgentCandidate.lowercased()) ||
                            low.contains("listen path") ||
                            low.contains("streamlocal")
                        )
                        return (nil, nil, finalSnap, rejected)
                    }
                    return (leg2, p, snap, false)
                }
                try? await Task.sleep(nanoseconds: 90_000_000)
            }

            if leg2.isRunning { leg2.terminate() }
            return (nil, nil, leg2Collector.snapshot(), false)
        }

        var attempt = await startLeg2(withAgentProxy: preparedAgent?.proxy)
        var finalRemoteAgentSocket: String? = preparedAgent != nil ? remoteAgentCandidate : nil
        var finalAgentMode: AgentRelayMode = preparedAgent?.proxy.mode ?? .unavailable(reason: L10n.tr("本机未发现可用 SSH 密钥或 Agent", "No usable SSH keys or agent found on this Mac"))

        if attempt.streamLocalRejected && !group.isCancelled {
            group.clearAgentProxy()
            preparedAgent = nil
            finalRemoteAgentSocket = nil
            finalAgentMode = .unavailable(reason: L10n.tr("远端 sshd 禁用了 StreamLocal 转发", "Remote sshd rejected StreamLocal Unix forwarding"))
            attempt = await startLeg2(withAgentProxy: nil)
        }

        guard let leg2 = attempt.proc, let remotePort = attempt.port, leg2.isRunning, !group.isCancelled else {
            if !group.isCancelled {
                await fail(RelayErrorClassifier.classify(stderr: attempt.stderr, fallback: L10n.tr("在 \(consumer.displayName) 开启反向端口失败", "Failed to bind reverse port on \(consumer.displayName)")))
            }
            return
        }

        if let remoteSock = finalRemoteAgentSocket {
            // Note: jump-credential consumer's temporary jump-agent socket is torn down with `group`,
            // so best-effort remote rm runs for native and ProxyJump consumers.
            if case .activatedJumpCredential = consumer.accessMode {
                // Inert socket in /tmp will be overwritten by StreamLocalBindUnlink on reuse
            } else {
                group.setRemoteAgentCleanup(
                    consumerTargetArgs: sshTargetArgs(for: consumer),
                    remoteSocketPath: remoteSock
                )
            }
        }

        let resolvedRemoteAgentSocket = finalRemoteAgentSocket
        let resolvedAgentMode = finalAgentMode

        await MainActor.run { [weak controller] in
            guard let controller else { return }
            guard controller.activeGroups[linkId]?.token == group.token else { return }
            guard let idx = controller.links.firstIndex(where: { $0.id == linkId }),
                  case .connecting = controller.links[idx].state,
                  controller.links[idx].deadline > ContinuousClock.now,
                  !group.isCancelled,
                  leg2.isRunning else {
                return
            }
            controller.links[idx].remotePort = remotePort
            controller.links[idx].remoteAgentSocket = resolvedRemoteAgentSocket
            controller.links[idx].agentMode = resolvedAgentMode
            controller.links[idx].state = .active
            controller.syncTimerState()
            if controller.links[idx].sshCommand != nil {
                controller.showNotice(L10n.tr("已连通 · 命令已复制，请去 \(consumer.displayName) 终端粘贴回车", "Connected · Command copied — paste in \(consumer.displayName) Terminal"), autoDismissAfter: 5.0)
            }
        }
    }
}
