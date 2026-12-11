import AppKit
import Combine
import SwiftUI
import BackhopCore

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var controller: BackhopController?

    func applicationWillTerminate(_ notification: Notification) {
        controller?.killAll()
    }
}

@MainActor
final class ClipboardWatcher: ObservableObject {
    private var cancellable: AnyCancellable?
    private var copiedActiveIds = Set<String>()

    func attach(to controller: BackhopController) {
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
struct BackhopApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @StateObject private var controller = BackhopController()
    @StateObject private var clipboardWatcher = ClipboardWatcher()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(controller: controller) {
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

        Window("Backhop · SSH 反向借道拓扑", id: "topology") {
            TopologyCanvasView(controller: controller)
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
            if let summary = controller.shortestRemaining {
                Text("\(summary.count) · \(summary.text)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(summary.low ? Color.orange : Color.primary)
            }
        }
    }

    private func bindLifecycleIfNeeded() {
        if appDelegate.controller == nil {
            appDelegate.controller = controller
            clipboardWatcher.attach(to: controller)
        }
    }

    private func openTopologyWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "topology")
    }
}
