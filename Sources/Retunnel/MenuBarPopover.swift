import AppKit
import SwiftUI
import RetunnelCore

struct MenuBarPopoverView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
    let onOpenTopology: () -> Void
    @State private var copiedLinkId: String?

    var body: some View {
        let _ = controller.displayTick
        let nowMono = ContinuousClock.now

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("Retunnel")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("v\(updater.currentVersionString)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                if !controller.activeLinks.isEmpty {
                    Text("\(controller.activeLinks.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.green.opacity(0.18), in: Capsule())
                        .foregroundStyle(.green)
                }
                Spacer()
                Button {
                    onOpenTopology()
                } label: {
                    Label("拓扑画布", systemImage: "network")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            // Update banner (only shown when a newer GitHub Release exists or update is in progress)
            updateBanner

            Divider()

            // Active & recent links
            if controller.links.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.swap")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("当前无生效的反向 SSH 通道")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("已自动解析 ~/.ssh/config 中 \(max(0, controller.topology.nodes.count - 1)) 台设备，打开画布拖线即通")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(controller.links) { link in
                            linkRow(link, nowMono: nowMono)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 280)
            }

            if let notice = controller.lastNotice {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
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

            Divider()

            // Footer controls
            HStack(spacing: 8) {
                if !controller.activeLinks.isEmpty {
                    Button(role: .destructive) {
                        controller.killAll()
                    } label: {
                        Label("全部熔断", systemImage: "bolt.slash.fill")
                            .font(.system(size: 11.5, weight: .medium))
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
                }
                .buttonStyle(.borderless)
                .help("重新读取 ~/.ssh/config")

                Button {
                    Task { await updater.checkForUpdates(userInitiated: true) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11.5))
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
            .padding(.vertical, 9)
        }
        .frame(width: 356)
    }

    @ViewBuilder
    private var updateBanner: some View {
        switch updater.state {
        case .available(let rel):
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("发现新版本 v\(rel.version)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("GitHub Releases 自动校检升级")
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
            .background(Color.accentColor.opacity(0.08))
        case .checking:
            Divider()
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在检查 GitHub 更新…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        case .downloading(let v):
            Divider()
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在下载 v\(v) 并校验 SHA-256…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        case .installing(let v):
            Divider()
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在安装 v\(v) 并重启…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        case .upToDate(let v):
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.green)
                Text("已是最新版本 v\(v)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        case .error(let msg):
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                Text(msg)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private func linkRow(_ link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(link, low: low))
                    .frame(width: 7, height: 7)
                Text("\(link.consumerName) ⇢ \(link.providerName)")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                switch link.state {
                case .active:
                    Text(link.formattedRemaining(at: nowMono))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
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
                HStack(spacing: 6) {
                    Text(cmd)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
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
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func statusColor(_ link: RelayLink, low: Bool) -> Color {
        switch link.state {
        case .active: return low ? .orange : .green
        case .connecting: return .blue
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
