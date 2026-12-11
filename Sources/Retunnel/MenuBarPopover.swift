import AppKit
import SwiftUI
import RetunnelCore

struct MenuBarPopoverView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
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
                         ? "\(max(0, controller.topology.nodes.count - 1)) 台 SSH 主机就绪"
                         : "\(controller.activeLinks.count) 条反向隧道生效中")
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
                        Text("拓扑画布")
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
                    Text("当前无生效的反向 SSH 通道")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text("打开中心发散拓扑画布，拖拽任意两台设备即可免密连通")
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
                        Label("全部断开", systemImage: "bolt.slash.fill")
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
                .help("重新读取 ~/.ssh/config")

                Button {
                    Task { await updater.checkForUpdates(userInitiated: true) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("检查 GitHub 新版本")

                Spacer()

                Button("退出") {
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
                    Text("发现新版本 v\(rel.version)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("GitHub Releases SHA-256 校验更新")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("更新并重启") {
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
            statusStrip(icon: nil, spinning: true, text: "正在检查 GitHub 更新…")
        case .downloading(let v):
            statusStrip(icon: nil, spinning: true, text: "正在下载 v\(v) 并校验 SHA-256…")
        case .installing(let v):
            statusStrip(icon: nil, spinning: true, text: "正在安装 v\(v) 并重启…")
        case .upToDate(let v):
            statusStrip(icon: "checkmark.circle.fill", iconColor: emerald, spinning: false, text: "已是最新版本 v\(v)")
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
                    Text("失败")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.red)
                case .stopping:
                    Text("断开中")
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
                    Button("重试") {
                        controller.createRelay(consumerId: link.consumerId, providerId: link.providerId, ttl: link.requestedTTL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("清除") {
                        controller.dismissFailed(linkId: link.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
                }
            } else if let cmd = link.sshCommand {
                VStack(alignment: .leading, spacing: 5) {
                    Text("在 \(link.consumerName) 终端粘贴回车，即可\(link.agentMode?.isActive == true ? "免密" : "")连入 \(link.providerName)")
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
                        .help("在终端打开 \(link.consumerName)")

                        Button {
                            copyText(cmd, id: link.id)
                        } label: {
                            Text(copiedLinkId == link.id ? "已复制" : "复制")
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
                        .help("立即断开")
                    }
                }
            } else if link.state.isLive {
                HStack {
                    Spacer()
                    Button("取消") {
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
