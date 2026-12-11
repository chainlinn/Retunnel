import AppKit
import SwiftUI

/// Lightweight AppKit scroll-wheel bridge enabling native macOS two-finger trackpad panning
/// and Command+Scroll zooming strictly inside the topology canvas frame.
struct CanvasTrackpadOverlay: NSViewRepresentable {
    let onPanDelta: (CGSize) -> Void
    let onZoomFactor: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPanDelta: onPanDelta, onZoomFactor: onZoomFactor)
    }

    func makeNSView(context: Context) -> TrackpadAnchorView {
        let view = TrackpadAnchorView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: TrackpadAnchorView, context: Context) {
        context.coordinator.onPanDelta = onPanDelta
        context.coordinator.onZoomFactor = onZoomFactor
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: TrackpadAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class TrackpadAnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            // Completely transparent to clicks and drags so SwiftUI gestures remain untouched.
            nil
        }
    }

    final class Coordinator {
        var onPanDelta: (CGSize) -> Void
        var onZoomFactor: (CGFloat) -> Void
        private weak var anchorView: NSView?
        private var monitor: Any?

        init(onPanDelta: @escaping (CGSize) -> Void, onZoomFactor: @escaping (CGFloat) -> Void) {
            self.onPanDelta = onPanDelta
            self.onZoomFactor = onZoomFactor
        }

        func attach(to view: NSView) {
            anchorView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      let view = self.anchorView,
                      let win = view.window,
                      event.window === win else {
                    return event
                }
                let ptInView = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(ptInView) else {
                    return event
                }

                if event.modifierFlags.contains(.command) {
                    let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 12
                    guard abs(dy) > 0.01 else { return event }
                    let factor = exp(dy * 0.008)
                    DispatchQueue.main.async {
                        self.onZoomFactor(factor)
                    }
                    return nil
                }

                let dx: CGFloat = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX * 14
                let dy: CGFloat = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 14
                guard abs(dx) > 0.05 || abs(dy) > 0.05 else { return event }
                DispatchQueue.main.async {
                    self.onPanDelta(CGSize(width: dx, height: dy))
                }
                return nil
            }
        }

        func detach() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
            anchorView = nil
        }

        deinit {
            detach()
        }
    }
}
