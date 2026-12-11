import AppKit
import Combine
import SwiftUI
import RetunnelCore

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var controller: RetunnelController?
    private var isShuttingDown = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, !isShuttingDown else { return .terminateNow }
        if controller.activeLinks.isEmpty && !controller.isProbing {
            return .terminateNow
        }
        isShuttingDown = true
        Task { @MainActor in
            await controller.shutdownAllForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
final class ClipboardWatcher: ObservableObject {
    private var cancellable: AnyCancellable?
    private var copiedActiveIds = Set<String>()

    func attach(to controller: RetunnelController) {
        cancellable = controller.$links.sink { [weak self] links in
            guard let self else { return }
            let liveIds = Set(links.map(\.id))
            self.copiedActiveIds = self.copiedActiveIds.intersection(liveIds)
            for link in links where link.state == .active {
                if let cmd = link.sshCommand, self.copiedActiveIds.insert(link.id).inserted {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                }
            }
        }
    }
}

@main
struct RetunnelApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @StateObject private var controller = RetunnelController()
    @StateObject private var updater = UpdateManager()
    @StateObject private var clipboardWatcher = ClipboardWatcher()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(controller: controller, updater: updater) {
                openTopologyWindow()
            }
            .onAppear {
                bindLifecycleIfNeeded()
            }
        } label: {
            menuBarLabel
                .onAppear {
                    bindLifecycleIfNeeded()
                }
        }
        .menuBarExtraStyle(.window)

        Window("Retunnel · SSH 反向借道拓扑", id: "topology") {
            TopologyCanvasView(controller: controller, updater: updater)
                .frame(minWidth: 780, minHeight: 520)
                .onAppear {
                    bindLifecycleIfNeeded()
                }
        }
        .defaultSize(width: 960, height: 620)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
            if let summary = controller.menuBarSummary {
                Text("\(summary.count) · \(summary.shortestText)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(summary.isLow ? Color.orange : Color.primary)
            }
        }
    }

    private func bindLifecycleIfNeeded() {
        if appDelegate.controller == nil {
            appDelegate.controller = controller
            clipboardWatcher.attach(to: controller)
            updater.startAutoChecks()
        }
    }

    private func openTopologyWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "topology")
    }
}
