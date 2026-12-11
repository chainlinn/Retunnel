import AppKit
import SwiftUI
import RetunnelCore

struct MenuBarPopoverView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
    @ObservedObject private var l10n = LocalizationStore.shared
    let onOpenTopology: () -> Void
    @State private var copiedLinkId: String?
    @Environment(\.colorScheme) private var colorScheme

    private var emerald: Color { Color(red: 0.14, green: 0.78, blue: 0.56) }
    private var cyanAccent: Color { Color(red: 0.16, green: 0.68, blue: 0.94) }

    var body: some View {
        let _ = controller.displayTick
        let nowMono = ContinuousClock.now

        VStack(alignment: .leading, spacing: 0) {
            // Apple Control-Center Header
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [emerald.opacity(0.22), cyanAccent.opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 28, height: 28)
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(colors: [emerald, cyanAccent], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                }

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Retunnel")
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        Text("v\(updater.currentVersionString)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Text(controller.activeLinks.isEmpty
                         ? L10n.tr("\(max(0, controller.topology.nodes.count - 1)) 台 SSH 主机就绪", "\(max(0, controller.topology.nodes.count - 1)) SSH hosts ready")
                         : L10n.tr("\(controller.activeLinks.count) 条反向隧道生效中", "\(controller.activeLinks.count) reverse tunnel(s) active"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(controller.activeLinks.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(emerald))
                }

                Spacer()

                Button {
                    onOpenTopology()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "circle.hexagongrid.fill")
                            .font(.system(size: 10.5))
                        Text(L10n.tr("拓扑画布", "Topology"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        LinearGradient(colors: [emerald, cyanAccent], startPoint: .leading, endPoint: .trailing),
                        in: Capsule()
                    )
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            updateBanner

            Divider().opacity(0.55)

            if controller.links.isEmpty {
                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 42, height: 42)
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                    Text(L10n.tr("当前无生效的反向 SSH 通道", "No active reverse SSH relays"))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text(L10n.tr("打开中心发散拓扑画布，拖拽任意两台设备即可免密连通", "Open Topology and drag between any two nodes to connect passwordlessly"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 18)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(controller.links) { link in
                            linkRow(link, nowMono: nowMono)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 290)
            }

            if let notice = controller.lastNotice {
                Divider().opacity(0.55)
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(emerald.opacity(0.85))
                    Text(notice)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }

            Divider().opacity(0.55)

            // Footer controls
            HStack(spacing: 10) {
                if !controller.activeLinks.isEmpty {
                    Button(role: .destructive) {
                        controller.killAll()
                    } label: {
                        Label(L10n.tr("全部断开", "Disconnect All"), systemImage: "bolt.slash.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                }

                Button {
                    controller.reloadConfig()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("重新读取 ~/.ssh/config", "Reload ~/.ssh/config"))

                Button {
                    Task { await updater.checkForUpdates(userInitiated: true) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("检查 GitHub 新版本", "Check for GitHub updates"))

                Button {
                    l10n.toggleQuickLanguage()
                } label: {
                    Text(l10n.isEnglish ? "EN" : "中")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("Switch UI to English / 切换英文界面", "切换简体中文 / Switch to Chinese"))

                Spacer()

                Button(L10n.tr("退出", "Quit")) {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 368)
    }

    @ViewBuilder
    private var updateBanner: some View {
        switch updater.state {
        case .available(let rel):
            Divider().opacity(0.55)
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5))
                    .foregroundStyle(cyanAccent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("发现新版本 v\(rel.version)", "Update Available: v\(rel.version)"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.tr("GitHub Releases SHA-256 校验更新", "SHA-256 verified release on GitHub"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.tr("更新并重启", "Update & Restart")) {
                    Task {
                        await updater.downloadAndInstall(release: rel) {
                            await controller.shutdownAllForQuit()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(cyanAccent.opacity(0.08))
        case .checking:
            statusStrip(icon: nil, spinning: true, text: L10n.tr("正在检查 GitHub 更新…", "Checking GitHub for updates…"))
        case .downloading(let v):
            statusStrip(icon: nil, spinning: true, text: L10n.tr("正在下载 v\(v) 并校验 SHA-256…", "Downloading v\(v) & verifying SHA-256…"))
        case .installing(let v):
            statusStrip(icon: nil, spinning: true, text: L10n.tr("正在安装 v\(v) 并重启…", "Installing v\(v) & relaunching…"))
        case .upToDate(let v):
            statusStrip(icon: "checkmark.circle.fill", iconColor: emerald, spinning: false, text: L10n.tr("已是最新版本 v\(v)", "Up to date (v\(v))"))
        case .error(let msg):
            statusStrip(icon: "exclamationmark.triangle", iconColor: .orange, spinning: false, text: msg)
        case .idle:
            EmptyView()
        }
    }

    private func statusStrip(icon: String?, iconColor: Color = .secondary, spinning: Bool, text: String) -> some View {
        VStack(spacing: 0) {
            Divider().opacity(0.55)
            HStack(spacing: 6) {
                if spinning {
                    ProgressView().controlSize(.mini)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5))
                        .foregroundStyle(iconColor)
                }
                Text(text)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6.5)
        }
    }

    @ViewBuilder
    private func linkRow(_ link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(link, low: low))
                    .frame(width: 7, height: 7)
                Text(link.consumerName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(statusColor(link, low: low))
                Text(link.providerName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))

                if let mode = link.agentMode, link.state == .active, mode.isActive {
                    Image(systemName: "key.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(emerald)
                        .help(mode.badgeText)
                }

                Spacer()

                switch link.state {
                case .active:
                    Text(link.formattedRemaining(at: nowMono))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(low ? Color.orange : Color.secondary)
                case .connecting(let stage):
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text(stage)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                case .failed:
                    Text(L10n.tr("失败", "Failed"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.red)
                case .stopping:
                    Text(L10n.tr("断开中", "Stopping"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            if case .failed(let reason) = link.state {
                HStack(spacing: 6) {
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red.opacity(0.9))
                        .lineLimit(2)
                    Spacer()
                    Button(L10n.tr("重试", "Retry")) {
                        controller.createRelay(consumerId: link.consumerId, providerId: link.providerId, ttl: link.requestedTTL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button(L10n.tr("清除", "Dismiss")) {
                        controller.dismissFailed(linkId: link.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
                }
            } else if let cmd = link.sshCommand {
                VStack(alignment: .leading, spacing: 5) {
                    Text(
                        link.agentMode?.isActive == true
                            ? L10n.tr("在 \(link.consumerName) 终端粘贴回车，即可免密连入 \(link.providerName)", "Paste in \(link.consumerName) Terminal to connect passwordlessly to \(link.providerName)")
                            : L10n.tr("在 \(link.consumerName) 终端粘贴回车，即可连入 \(link.providerName)", "Paste in \(link.consumerName) Terminal to reach \(link.providerName)")
                    )
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(cmd)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()

                        Button {
                            controller.openConsumerTerminal(for: link)
                        } label: {
                            Image(systemName: "terminal")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help(L10n.tr("在终端打开 \(link.consumerName)", "Open \(link.consumerName) in Terminal"))

                        Button {
                            copyText(cmd, id: link.id)
                        } label: {
                            Text(copiedLinkId == link.id ? L10n.tr("已复制", "Copied") : L10n.tr("复制", "Copy"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("+30m") {
                            controller.extend(linkId: link.id, by: 1800)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button {
                            controller.disconnect(linkId: link.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(L10n.tr("立即断开", "Disconnect now"))
                    }
                }
            } else if link.state.isLive {
                HStack {
                    Spacer()
                    Button(L10n.tr("取消", "Cancel")) {
                        controller.disconnect(linkId: link.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07), lineWidth: 0.8)
        )
    }

    private func statusColor(_ link: RelayLink, low: Bool) -> Color {
        switch link.state {
        case .active: return low ? .orange : emerald
        case .connecting: return cyanAccent
        case .stopping: return .gray
        case .failed: return .red
        }
    }

    private func copyText(_ value: String, id: String) {
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.setString(value, forType: .string)
        guard ok else { return }
        copiedLinkId = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedLinkId == id { copiedLinkId = nil }
        }
    }
}
