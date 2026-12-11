import SwiftUI
import RetunnelCore

enum RelayCommandKind: String, CaseIterable, Identifiable {
    case ssh = "SSH"
    case scp = "SCP"
    case rsync = "rsync"

    var id: String { rawValue }
}

struct RetunnelTheme {
    let colorScheme: ColorScheme

    var canvasBg: Color {
        colorScheme == .dark
            ? Color(red: 0.086, green: 0.094, blue: 0.114)
            : Color(red: 0.949, green: 0.955, blue: 0.967)
    }
    var chromeBg: Color {
        colorScheme == .dark
            ? Color(red: 0.110, green: 0.118, blue: 0.141)
            : Color(red: 0.980, green: 0.984, blue: 0.990)
    }
    var cardBg: Color {
        colorScheme == .dark
            ? Color(red: 0.137, green: 0.149, blue: 0.176)
            : Color.white
    }
    var borderSubtle: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.09)
            : Color.black.opacity(0.09)
    }
    var doneColor: Color { Color(red: 0.18, green: 0.78, blue: 0.52) }
    var cyanColor: Color { Color(red: 0.24, green: 0.68, blue: 0.92) }
    var accentColor: Color { Color.accentColor }
}

struct SheetCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) { action() }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(0.055), in: Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Docked inspector shown when a solid node is selected once (quick actions + verified Host Key fingerprint
/// while still keeping click-to-link active for picking a second target node).
struct NodeQuickInspectorSheet: View {
    @ObservedObject var controller: RetunnelController
    let node: SSHNode
    let theme: RetunnelTheme
    let onDismiss: () -> Void

    var body: some View {
        let probe = controller.probeStates[node.id] ?? .unknown
        let identity = controller.nodeIdentities[node.id]
        let isProbing: Bool = {
            if case .probing = probe { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: node.isLocal ? "laptopcomputer" : "server.rack")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(node.isLocal ? theme.accentColor : theme.cyanColor)

                Text(node.displayName)
                    .font(.system(size: 12.5, weight: .semibold))

                if let fp = identity?.shortFingerprint {
                    Label(fp, systemImage: "checkmark.shield.fill")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.doneColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(theme.doneColor.opacity(0.12), in: Capsule())
                        .help("SSHD 主机公钥指纹（纯 SSH 物理身份）：\(identity?.primaryFingerprint ?? fp)")
                }

                if case .reachable(let ms) = probe {
                    Text("\(ms)ms")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.055), in: Capsule())
                } else if case .unreachable(let reason) = probe {
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }

                Spacer()

                Text(node.isLocal
                     ? "再点击任意远端节点，即可让它反向连回本机"
                     : "已选为发起端 · 再点击另一节点建反向 SSH（Esc 取消）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                SheetCloseButton(action: onDismiss)
            }

            HStack(spacing: 8) {
                if node.isLocal {
                    let ipPreview = controller.localIdentity.localAddresses.sorted().prefix(2).joined(separator: " · ")
                    Text("本机地址：\(ipPreview.isEmpty ? "localhost" : ipPreview)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("\(node.effectiveUser)@\(node.hostName ?? node.alias):\(node.port)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let rHost = identity?.remoteHostname, rHost.lowercased() != node.alias.lowercased() {
                        Text("(\(rHost))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                if !node.isLocal {
                    Button {
                        controller.openNodeTerminal(node: node)
                    } label: {
                        Label("打开终端", systemImage: "terminal")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if case .activatedJumpCredential = node.accessMode {
                        // Jump-credential nodes are Ring-2 leaves by default
                    } else {
                        Button {
                            controller.discoverOuterHosts(forNodeId: node.id, silentIfEmpty: false)
                        } label: {
                            Label("扫描下游", systemImage: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(controller.isDiscovering)
                    }

                    Button {
                        controller.probeNode(id: node.id)
                    } label: {
                        Label(isProbing ? "探测中…" : "探测指纹", systemImage: "waveform.path.ecg")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isProbing)

                    if node.accessMode.isActivatedGhost {
                        Button("取消激活", role: .destructive) {
                            withAnimation(.snappy(duration: 0.18)) {
                                controller.deactivateNode(id: node.id)
                                onDismiss()
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

/// Docked sheet for activating a discovered 1st-hop outer ghost host.
struct GhostActivationSheet: View {
    @ObservedObject var controller: RetunnelController
    let ghost: DiscoveredGhostHost
    @Binding var persistToConfig: Bool
    let theme: RetunnelTheme
    let onDismiss: () -> Void

    var body: some View {
        let state = controller.ghostStates[ghost.id] ?? .idle
        let isActivating: Bool = {
            if case .activating = state { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle().strokeBorder(theme.cyanColor, lineWidth: 1.5).frame(width: 7, height: 7)
                Text("激活外围直连机 · \(ghost.alias)")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("经由 \(ghost.viaDisplayName)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(theme.cyanColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1.5)
                    .background(theme.cyanColor.opacity(0.12), in: Capsule())
                if !ghost.subtitle.isEmpty {
                    Text(ghost.subtitle)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("仅 1 跳直连下游 · 默认仅内存生效 · 0 改动远端")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                SheetCloseButton(action: onDismiss)
            }

            HStack(spacing: 10) {
                Toggle(isOn: $persistToConfig) {
                    Text("同时同步到 ~/.ssh/retunnel.conf（系统终端也可直接 ssh \(ghost.alias)）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .disabled(isActivating)

                Spacer()

                Button("隐藏") {
                    withAnimation(.snappy(duration: 0.18)) {
                        controller.dismissGhostHost(id: ghost.id)
                        onDismiss()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isActivating)

                Button {
                    controller.activateGhostHost(ghost, persistToConfig: persistToConfig)
                } label: {
                    HStack(spacing: 5) {
                        if isActivating { ProgressView().controlSize(.mini).scaleEffect(0.72) }
                        Text(isActivating ? "探活激活中…" : "激活借道")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5.5)
                    .background(theme.accentColor, in: RoundedRectangle(cornerRadius: 7))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(isActivating)
            }

            if case .failed(let reason) = state {
                Text("激活失败：\(reason)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Docked draft sheet showing exact physical hop-by-hop data path before establishing a reverse SSH relay.
struct DraftRelaySheet: View {
    let consumer: SSHNode
    let provider: SSHNode
    let routePlan: RelayRoutePlan?
    @Binding var ttl: RelayTTL
    let theme: RetunnelTheme
    let onSwap: () -> Void
    let onCreate: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("让 \(consumer.displayName) 反向 SSH 连入 \(provider.displayName)")
                    .font(.system(size: 12.5, weight: .semibold))

                if !provider.isLocal {
                    Button(action: onSwap) {
                        Text("⇄")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("反转方向")
                }

                if let plan = routePlan {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9.5))
                        Text(plan.formattedPath)
                            .font(.system(size: 10, design: .monospaced))
                        Text("· \(plan.hopCount) 跳")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(plan.isLongPath ? Color.orange : theme.cyanColor)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2)
                    .background((plan.isLongPath ? Color.orange : theme.cyanColor).opacity(0.12), in: Capsule())
                    .lineLimit(1)
                }

                Spacer()

                Text("单密钥只读代理 · 断开即销毁 · 0 残留")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                SheetCloseButton(action: onDismiss)
            }

            HStack(spacing: 8) {
                Text("保持")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                ForEach(RelayTTL.allCases) { opt in
                    let on = ttl == opt
                    Button {
                        ttl = opt
                    } label: {
                        Text(opt.label)
                            .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? theme.accentColor : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(on ? theme.accentColor.opacity(0.15) : Color.primary.opacity(0.05), in: Capsule())
                            .overlay(Capsule().strokeBorder(on ? theme.accentColor.opacity(0.45) : Color.clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if provider.isLocal {
                    Text("需开启本机「远程登录 (SSH)」")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }

                Spacer()

                Button(action: onCreate) {
                    Text("建立反向 SSH")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(theme.accentColor, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Docked inspector for an active / connecting / failed reverse SSH relay, featuring
/// SSH/SCP/rsync command switcher, physical route display, and one-click end-to-end verification.
struct ActiveRelayInspectorSheet: View {
    @ObservedObject var controller: RetunnelController
    let link: RelayLink
    let nowMono: ContinuousClock.Instant
    let theme: RetunnelTheme
    @Binding var copiedTag: String?
    let onCopy: (String, String) -> Void
    let onSelectLink: (String?) -> Void

    @State private var selectedCommandKind: RelayCommandKind = .ssh

    private var activeCommandText: String? {
        switch selectedCommandKind {
        case .ssh: return link.sshCommand
        case .scp: return link.scpCommand
        case .rsync: return link.rsyncCommand
        }
    }

    var body: some View {
        let low = link.isLowTTL(at: nowMono)
        let tone: Color = link.state == .active ? (low ? .orange : theme.doneColor) : (link.state.isLive ? theme.cyanColor : .red)

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(tone).frame(width: 7, height: 7)
                Text("\(link.consumerName) ──▶ \(link.providerName)")
                    .font(.system(size: 12.5, weight: .semibold))

                if let port = link.remotePort, link.state == .active {
                    Text("127.0.0.1:\(port)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(tone)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(tone.opacity(0.12), in: Capsule())
                }

                if let mode = link.agentMode, link.state == .active {
                    Text(mode.badgeText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(mode.isActive ? theme.doneColor : .orange)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background((mode.isActive ? theme.doneColor : Color.orange).opacity(0.12), in: Capsule())
                }

                if link.routePath.count >= 2 {
                    Text(link.routePath.joined(separator: " → "))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.05), in: Capsule())
                        .lineLimit(1)
                }

                if link.state == .active {
                    verificationBadge
                    Text("剩余 \(link.formattedRemaining(at: nowMono))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.055), in: Capsule())
                }

                Spacer()

                SheetCloseButton { onSelectLink(nil) }
            }

            if case .failed(let reason) = link.state {
                HStack(spacing: 10) {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                    Spacer()
                    Button("重试 (\(link.requestedTTL.label))") {
                        let nextId = controller.createRelay(
                            consumerId: link.consumerId,
                            providerId: link.providerId,
                            ttl: link.requestedTTL
                        )
                        onSelectLink(nextId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("清除") {
                        controller.dismissFailed(linkId: link.id)
                        onSelectLink(nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if let cmd = activeCommandText {
                HStack(spacing: 7) {
                    // Compact SSH / SCP / rsync mode switcher
                    HStack(spacing: 2) {
                        ForEach(RelayCommandKind.allCases) { kind in
                            let on = selectedCommandKind == kind
                            Button {
                                selectedCommandKind = kind
                            } label: {
                                Text(kind.rawValue)
                                    .font(.system(size: 10, weight: on ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(on ? theme.accentColor : .secondary)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 3.5)
                                    .background(on ? theme.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))

                    Text(cmd)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))

                    Button {
                        controller.openConsumerTerminal(for: link)
                    } label: {
                        Label("终端打开 \(link.consumerName)", systemImage: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.doneColor)
                    .controlSize(.small)

                    Button(copiedTag == "\(selectedCommandKind.rawValue)-\(link.id)" ? "已复制 ✓" : "复制") {
                        onCopy(cmd, "\(selectedCommandKind.rawValue)-\(link.id)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        controller.verifyRelay(linkId: link.id)
                    } label: {
                        if case .verifying = link.verificationState {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Text("验证")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("在 \(link.consumerName) 上自动执行只读免密握手测试")

                    Button("+30m") {
                        controller.extend(linkId: link.id, by: 1800)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("断开", role: .destructive) {
                        withAnimation(.snappy(duration: 0.18)) {
                            controller.disconnect(linkId: link.id)
                            onSelectLink(nil)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                }
            } else if case .connecting(let stage) = link.state {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(stage)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", role: .destructive) {
                        controller.disconnect(linkId: link.id)
                        onSelectLink(nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var verificationBadge: some View {
        switch link.verificationState {
        case .idle:
            EmptyView()
        case .verifying:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini).scaleEffect(0.6)
                Text("验证中")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.cyanColor)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background(theme.cyanColor.opacity(0.12), in: Capsule())
        case .verified(let ms):
            Label("已验 \(ms)ms", systemImage: "checkmark.circle.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(theme.doneColor)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 1.5)
                .background(theme.doneColor.opacity(0.12), in: Capsule())
        case .failed(let msg):
            Label("验证未过", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 1.5)
                .background(Color.orange.opacity(0.12), in: Capsule())
                .help(msg)
        }
    }
}
