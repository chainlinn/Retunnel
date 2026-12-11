import AppKit
import SwiftUI
import RetunnelCore

private struct PendingDraft: Equatable {
    var consumerId: String
    var providerId: String
    var ttl: RelayTTL = .min30
}

struct TopologyCanvasView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var positions: [String: CGPoint] = [:]
    @State private var ghostPositions: [String: CGPoint] = [:]
    @State private var depths: [String: Int] = [:]
    @State private var pinnedNodeIds = Set<String>()
    @State private var nodeDragOrigins: [String: CGPoint] = [:]
    @State private var canvasSize: CGSize = CGSize(width: 980, height: 640)

    // Pan & Zoom camera state (Apple Freeform-style world navigation)
    @State private var panOffset: CGSize = .zero
    @State private var activePanDelta: CGSize = .zero
    @State private var zoomScale: CGFloat = 1.0
    @State private var activeMagnify: CGFloat = 1.0

    @State private var selectedSourceId: String?
    @State private var selectedGhostId: String?
    @State private var persistActivatedToConfig: Bool = false
    @State private var draggingFromId: String?
    @State private var dragPoint: CGPoint?
    @State private var hoveredNodeId: String?
    @State private var hoverCardId: String?
    @State private var pendingDraft: PendingDraft?
    @State private var selectedLinkId: String?
    @State private var copiedTag: String?

    private let hubSize: CGFloat = 78
    private let nodeWidth: CGFloat = 152
    private let nodeHeight: CGFloat = 50
    private let ghostWidth: CGFloat = 150
    private let ghostHeight: CGFloat = 46

    private var emerald: Color { Color(red: 0.14, green: 0.78, blue: 0.56) }
    private var cyanAccent: Color { Color(red: 0.16, green: 0.68, blue: 0.94) }

    private var effectivePan: CGSize {
        CGSize(
            width: panOffset.width + activePanDelta.width,
            height: panOffset.height + activePanDelta.height
        )
    }

    private var effectiveScale: CGFloat {
        min(1.60, max(0.55, zoomScale * activeMagnify))
    }

    private var isCameraTransformed: Bool {
        abs(panOffset.width) > 2 || abs(panOffset.height) > 2 || abs(zoomScale - 1.0) > 0.02
    }

    var body: some View {
        let _ = controller.displayTick
        let nowMono = ContinuousClock.now
        let hasConnecting = controller.links.contains {
            if case .connecting = $0.state { return true }
            return false
        }

        GeometryReader { geo in
            let center = canvasCenter(for: geo.size)
            let radii = orbitalRadii(for: geo.size)
            let hasOuterRing = depths.values.contains { $0 >= 2 }
            let hasGhostRing = !controller.ghostHosts.isEmpty

            ZStack {
                // Fixed ambient backdrop + pan/zoom gesture catcher on empty canvas
                viewportBackdrop(center: center, radii: radii)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        resetCameraAndLayout(resetPins: false)
                    }
                    .onTapGesture {
                        withAnimation(.snappy(duration: 0.22)) {
                            clearTransientSelection()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 3, coordinateSpace: .named("viewport"))
                            .onChanged { value in
                                activePanDelta = value.translation
                            }
                            .onEnded { value in
                                panOffset = CGSize(
                                    width: panOffset.width + value.translation.width,
                                    height: panOffset.height + value.translation.height
                                )
                                activePanDelta = .zero
                            }
                    )

                // Pannable + Zoomable World Layer
                ZStack {
                    // Orbital radar rings + infinite-feel dot matrix
                    worldOrbitsAndGrid(center: center, radii: radii, hasOuterRing: hasOuterRing, hasGhostRing: hasGhostRing)
                        .allowsHitTesting(false)

                    // Layer 1: Quiet forward SSH reachability curves
                    staticEdgesLayer

                    // Layer 1b: Faint dashed discovery edges leading to outer ghost machines
                    ghostEdgesLayer

                    // Layer 2: Luminous static reverse tunnel arcs with crisp arrowheads
                    staticReverseArcsLayer(nowMono: nowMono)

                    // Layer 2b: Lightweight animated pulse ONLY while a relay is handshaking
                    if hasConnecting && !reduceMotion {
                        connectingArcsLayer
                    }

                    // Layer 3: Live elastic drag-to-connect arc
                    if let fromId = draggingFromId, let start = positions[fromId], let end = dragPoint {
                        liveDragArc(from: start, to: end, isOverTarget: hoveredNodeId != nil)
                    }

                    // Layer 4: Outer discoverable dashed/blurred ghost relay nodes
                    ForEach(controller.ghostHosts) { ghost in
                        if let pos = ghostPositions[ghost.id] {
                            ghostNodeCard(ghost: ghost, pos: pos)
                        }
                    }

                    // Layer 5: Solid radial nodes (Central Mac Hub + Orbiting Satellite Glass Pills)
                    ForEach(controller.topology.nodes) { node in
                        if let pos = positions[node.id] {
                            if node.isLocal {
                                centerHubNode(node: node, pos: pos)
                            } else {
                                satelliteNodeCard(node: node, pos: pos)
                            }
                        }
                    }

                    // Layer 6: Floating midpoint tunnel pills (clickable to inspect)
                    ForEach(controller.links) { link in
                        if let from = positions[link.consumerId], let to = positions[link.providerId] {
                            let mid = arcMidpoint(from: from, to: to, lift: Self.arcLift)
                            arcPill(link: link, nowMono: nowMono)
                                .position(mid)
                        }
                    }
                }
                .coordinateSpace(name: "world")
                .scaleEffect(effectiveScale, anchor: .center)
                .offset(effectivePan)

                // Fixed Apple Liquid-Glass HUD Chrome (Top Bar + Floating Notice Toast + Bottom Dock + Bottom-Right Zoom Pill)
                VStack(spacing: 0) {
                    floatingTopHUD
                        .padding(.top, 12)
                        .padding(.leading, 78) // Clear macOS traffic lights cleanly
                        .padding(.trailing, 16)

                    if let notice = controller.lastNotice {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(cyanAccent)
                            Text(notice)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 6.5)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(cyanAccent.opacity(0.28), lineWidth: 0.9)
                        )
                        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 10, y: 4)
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    Spacer()

                    ZStack(alignment: .bottomTrailing) {
                        HStack {
                            Spacer(minLength: 0)
                            bottomFloatingDock(nowMono: nowMono)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 22)

                        zoomControlCapsule
                            .padding(.trailing, 16)
                    }
                    .padding(.bottom, 18)
                }
            }
            .coordinateSpace(name: "viewport")
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { value in
                        activeMagnify = value
                    }
                    .onEnded { value in
                        zoomScale = min(1.60, max(0.55, zoomScale * value))
                        activeMagnify = 1.0
                    }
            )
            .onExitCommand {
                withAnimation(.snappy(duration: 0.2)) {
                    clearTransientSelection()
                }
            }
            .onAppear {
                canvasSize = geo.size
                recomputeRadialLayout(in: geo.size, force: positions.isEmpty)
            }
            .onChange(of: geo.size) { _, newSize in
                canvasSize = newSize
                if pinnedNodeIds.isEmpty {
                    recomputeRadialLayout(in: newSize, force: true)
                } else {
                    positions[SSHNode.localNodeID] = canvasCenter(for: newSize)
                    recomputeGhostPositions(in: newSize)
                }
            }
            .onChange(of: controller.topology) { _, _ in
                recomputeRadialLayout(in: canvasSize, force: false)
            }
            .onChange(of: controller.ghostHosts) { _, _ in
                withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                    recomputeGhostPositions(in: canvasSize)
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private func clearTransientSelection() {
        selectedSourceId = nil
        selectedGhostId = nil
        selectedLinkId = nil
        pendingDraft = nil
        draggingFromId = nil
        dragPoint = nil
        hoveredNodeId = nil
    }

    private func resetCameraAndLayout(resetPins: Bool) {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
            panOffset = .zero
            activePanDelta = .zero
            zoomScale = 1.0
            activeMagnify = 1.0
            if resetPins {
                pinnedNodeIds.removeAll()
                recomputeRadialLayout(in: canvasSize, force: true)
            }
        }
    }

    // MARK: - Spatial Apple Backdrop & Concentric Radar Orbits

    private func viewportBackdrop(center: CGPoint, radii: (r1: CGSize, r2: CGSize, r3: CGSize)) -> some View {
        ZStack {
            if colorScheme == .dark {
                LinearGradient(
                    colors: [
                        Color(red: 0.085, green: 0.095, blue: 0.118),
                        Color(red: 0.062, green: 0.070, blue: 0.088)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.962, green: 0.969, blue: 0.980),
                        Color(red: 0.930, green: 0.941, blue: 0.960)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            RadialGradient(
                colors: [
                    (controller.activeLinks.isEmpty ? cyanAccent : emerald).opacity(colorScheme == .dark ? 0.13 : 0.085),
                    Color.clear
                ],
                center: UnitPoint(
                    x: max(0.05, min(0.95, (center.x + effectivePan.width) / max(1, canvasSize.width))),
                    y: max(0.05, min(0.95, (center.y + effectivePan.height) / max(1, canvasSize.height)))
                ),
                startRadius: 10,
                endRadius: max(radii.r1.width, radii.r1.height) * 1.25 * effectiveScale
            )
        }
    }

    private func worldOrbitsAndGrid(center: CGPoint, radii: (r1: CGSize, r2: CGSize, r3: CGSize), hasOuterRing: Bool, hasGhostRing: Bool) -> some View {
        Canvas { ctx, size in
            // Extended dot field so panning feels boundless like Apple Freeform
            let step: CGFloat = 28
            let pad: CGFloat = 420
            var dots = Path()
            var y: CGFloat = -pad
            while y < size.height + pad {
                var x: CGFloat = -pad
                while x < size.width + pad {
                    dots.addEllipse(in: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6))
                    x += step
                }
                y += step
            }
            ctx.fill(dots, with: .color(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.052)))

            // Ring 1 (Direct SSH hosts orbit)
            let ring1Rect = CGRect(
                x: center.x - radii.r1.width,
                y: center.y - radii.r1.height,
                width: radii.r1.width * 2,
                height: radii.r1.height * 2
            )
            ctx.stroke(
                Path(ellipseIn: ring1Rect),
                with: .color(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.075)),
                style: StrokeStyle(lineWidth: 1, dash: [4, 6])
            )

            // Ring 2 (ProxyJump downstream orbit)
            if hasOuterRing || hasGhostRing {
                let ring2Rect = CGRect(
                    x: center.x - radii.r2.width,
                    y: center.y - radii.r2.height,
                    width: radii.r2.width * 2,
                    height: radii.r2.height * 2
                )
                ctx.stroke(
                    Path(ellipseIn: ring2Rect),
                    with: .color(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.055)),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 8])
                )
            }

            // Ring 3 (Outer radar ghost orbit when both Ring 2 & ghosts are present)
            if hasOuterRing && hasGhostRing {
                let ring3Rect = CGRect(
                    x: center.x - radii.r3.width,
                    y: center.y - radii.r3.height,
                    width: radii.r3.width * 2,
                    height: radii.r3.height * 2
                )
                ctx.stroke(
                    Path(ellipseIn: ring3Rect),
                    with: .color(cyanAccent.opacity(colorScheme == .dark ? 0.08 : 0.09)),
                    style: StrokeStyle(lineWidth: 1, dash: [2, 9])
                )
            }
        }
    }

    // MARK: - Floating Apple Top HUD & Zoom Capsule

    private var floatingTopHUD: some View {
        HStack(spacing: 10) {
            // Left identity & status glass capsule
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(colors: [emerald, cyanAccent], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )

                Text("Retunnel")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))

                Divider()
                    .frame(height: 12)
                    .opacity(0.45)

                Text("\(max(0, controller.topology.nodes.count - 1)) 台主机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                if !controller.ghostHosts.isEmpty {
                    Text("+\(controller.ghostHosts.count) 可激活")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(cyanAccent)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(cyanAccent.opacity(0.13), in: Capsule())
                }

                if !controller.activeLinks.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(emerald)
                            .frame(width: 6, height: 6)
                        Text("\(controller.activeLinks.count) 条生效")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(emerald)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(emerald.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6.5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 10, y: 3)

            Spacer()

            // Right floating action capsules
            HStack(spacing: 6) {
                if let rel = updater.state.availableRelease {
                    Button {
                        Task {
                            await updater.downloadAndInstall(release: rel) {
                                await controller.shutdownAllForQuit()
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 11.5))
                            Text("升级 v\(rel.version)")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(Color.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 2) {
                    hudIconButton(
                        title: controller.isDiscovering ? "扫描中" : "发现外围",
                        systemImage: "antenna.radiowaves.left.and.right",
                        isSpinning: controller.isDiscovering,
                        disabled: controller.isDiscovering
                    ) {
                        controller.discoverOuterHosts(silentIfEmpty: false)
                    }

                    Divider().frame(height: 13).opacity(0.35)

                    hudIconButton(
                        title: controller.isProbing ? "探测中" : "测连通",
                        systemImage: "waveform.path.ecg",
                        isSpinning: controller.isProbing,
                        disabled: controller.isProbing
                    ) {
                        controller.probeAllNodes()
                    }

                    Divider().frame(height: 13).opacity(0.35)

                    hudIconButton(title: "刷新", systemImage: "arrow.clockwise") {
                        controller.reloadConfig()
                        resetCameraAndLayout(resetPins: true)
                    }

                    if !pinnedNodeIds.isEmpty || isCameraTransformed {
                        Divider().frame(height: 13).opacity(0.35)
                        hudIconButton(title: "归位", systemImage: "scope") {
                            resetCameraAndLayout(resetPins: true)
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 10, y: 3)

                if !controller.activeLinks.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            controller.killAll()
                            selectedLinkId = nil
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "bolt.slash.fill")
                                .font(.system(size: 11))
                            Text("全部断开")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.88), in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .shadow(color: Color.red.opacity(0.24), radius: 8, y: 3)
                }
            }
        }
    }

    private var zoomControlCapsule: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    zoomScale = max(0.55, zoomScale - 0.15)
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("缩小画布")

            Button {
                resetCameraAndLayout(resetPins: false)
            } label: {
                Text("\(Int((effectiveScale * 100).rounded()))%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 38)
            }
            .buttonStyle(.plain)
            .help("重置居中与 100% 缩放（也可双击画布空白处）")

            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    zoomScale = min(1.60, zoomScale + 0.15)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("放大画布")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.06), radius: 8, y: 2)
    }

    private func hudIconButton(
        title: String,
        systemImage: String,
        isSpinning: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isSpinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.72)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(disabled ? .tertiary : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Radial Edges, Ghost Edges & Reverse Tunnel Arcs

    private var staticEdgesLayer: some View {
        Canvas { ctx, _ in
            let lineColor = Color.primary.opacity(colorScheme == .dark ? 0.15 : 0.13)
            for edge in controller.topology.staticEdges {
                guard let from = positions[edge.from], let to = positions[edge.to] else { continue }
                let trimmedFrom = trimPoint(from: from, toward: to, nodeId: edge.from)
                let trimmedTo = trimPoint(from: to, toward: from, nodeId: edge.to)
                var path = Path()
                path.move(to: trimmedFrom)
                let mid = CGPoint(x: (trimmedFrom.x + trimmedTo.x) / 2, y: (trimmedFrom.y + trimmedTo.y) / 2)
                path.addQuadCurve(to: trimmedTo, control: mid)
                ctx.stroke(
                    path,
                    with: .color(lineColor),
                    style: StrokeStyle(lineWidth: 1.25, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }

    private var ghostEdgesLayer: some View {
        Canvas { ctx, _ in
            for ghost in controller.ghostHosts {
                guard let from = positions[ghost.viaNodeId], let to = ghostPositions[ghost.id] else { continue }
                let isSelected = selectedGhostId == ghost.id
                let isActivating: Bool = {
                    if case .activating = controller.ghostStates[ghost.id] { return true }
                    return false
                }()
                let start = trimPoint(from: from, toward: to, nodeId: ghost.viaNodeId)
                let end = trimRectPoint(from: to, toward: from, width: ghostWidth, height: ghostHeight, extraGap: 4)
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)
                let strokeColor: Color = (isSelected || isActivating)
                    ? cyanAccent.opacity(0.62)
                    : Color.primary.opacity(colorScheme == .dark ? 0.17 : 0.15)
                ctx.stroke(
                    path,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: (isSelected || isActivating) ? 1.5 : 1.1, lineCap: .round, dash: [4, 5])
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func staticReverseArcsLayer(nowMono: ContinuousClock.Instant) -> some View {
        Canvas { ctx, _ in
            for link in controller.links {
                if case .connecting = link.state, !reduceMotion { continue }
                guard let rawFrom = positions[link.consumerId], let rawTo = positions[link.providerId] else { continue }
                let ctrl = arcControlPoint(from: rawFrom, to: rawTo, lift: Self.arcLift)
                let start = trimPoint(from: rawFrom, toward: ctrl, nodeId: link.consumerId)
                let end = trimPoint(from: rawTo, toward: ctrl, nodeId: link.providerId, extraGap: 7)

                var path = Path()
                path.move(to: start)
                path.addQuadCurve(to: end, control: ctrl)

                let isSelected = selectedLinkId == link.id
                let low = link.isLowTTL(at: nowMono)
                let primaryColor: Color
                let endColor: Color
                switch link.state {
                case .active:
                    primaryColor = low ? .orange : emerald
                    endColor = low ? Color(red: 1.0, green: 0.45, blue: 0.15) : cyanAccent
                case .connecting:
                    primaryColor = cyanAccent
                    endColor = .blue
                case .failed:
                    primaryColor = .red
                    endColor = .red
                case .stopping:
                    primaryColor = .gray
                    endColor = .gray
                }

                if link.state == .active {
                    ctx.stroke(
                        path,
                        with: .color(primaryColor.opacity(isSelected ? 0.30 : 0.16)),
                        style: StrokeStyle(lineWidth: isSelected ? 9 : 6, lineCap: .round)
                    )
                }

                let shading: GraphicsContext.Shading = .linearGradient(
                    Gradient(colors: [primaryColor.opacity(isSelected ? 1.0 : 0.92), endColor.opacity(isSelected ? 1.0 : 0.92)]),
                    startPoint: start,
                    endPoint: end
                )
                let style: StrokeStyle = link.state == .active
                    ? StrokeStyle(lineWidth: isSelected ? 2.8 : 2.2, lineCap: .round)
                    : StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [6, 5])
                ctx.stroke(path, with: shading, style: style)

                let arrow = arrowheadPath(tip: end, control: ctrl, length: isSelected ? 10 : 8.5, halfWidth: isSelected ? 5.2 : 4.4)
                ctx.fill(arrow, with: .color(endColor.opacity(isSelected ? 1.0 : 0.94)))
            }
        }
        .allowsHitTesting(false)
    }

    private var connectingArcsLayer: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10.0) * 32.0)
            Canvas { ctx, _ in
                for link in controller.links {
                    guard case .connecting = link.state else { continue }
                    guard let rawFrom = positions[link.consumerId], let rawTo = positions[link.providerId] else { continue }
                    let ctrl = arcControlPoint(from: rawFrom, to: rawTo, lift: Self.arcLift)
                    let start = trimPoint(from: rawFrom, toward: ctrl, nodeId: link.consumerId)
                    let end = trimPoint(from: rawTo, toward: ctrl, nodeId: link.providerId, extraGap: 7)
                    var path = Path()
                    path.move(to: start)
                    path.addQuadCurve(to: end, control: ctrl)
                    ctx.stroke(
                        path,
                        with: .color(cyanAccent.opacity(0.92)),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [7, 5], dashPhase: phase)
                    )
                    ctx.fill(arrowheadPath(tip: end, control: ctrl, length: 8.5, halfWidth: 4.4), with: .color(cyanAccent))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func liveDragArc(from rawFrom: CGPoint, to rawTo: CGPoint, isOverTarget: Bool) -> some View {
        Canvas { ctx, _ in
            let ctrl = arcControlPoint(from: rawFrom, to: rawTo, lift: 36)
            let start = trimPoint(from: rawFrom, toward: ctrl, nodeId: draggingFromId ?? "")
            var path = Path()
            path.move(to: start)
            path.addQuadCurve(to: rawTo, control: ctrl)

            let color = isOverTarget ? emerald : cyanAccent
            ctx.stroke(
                path,
                with: .color(color.opacity(0.22)),
                style: StrokeStyle(lineWidth: 7, lineCap: .round)
            )
            ctx.stroke(
                path,
                with: .linearGradient(Gradient(colors: [emerald, color]), startPoint: start, endPoint: rawTo),
                style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [7, 5])
            )
            ctx.fill(arrowheadPath(tip: rawTo, control: ctrl, length: 9.5, halfWidth: 5), with: .color(color))
        }
        .allowsHitTesting(false)
    }

    // MARK: - Outer Discoverable Dashed & Blurred Ghost Relay Node

    @ViewBuilder
    private func ghostNodeCard(ghost: DiscoveredGhostHost, pos: CGPoint) -> some View {
        let isSelected = selectedGhostId == ghost.id
        let isHovered = hoverCardId == ghost.id
        let state = controller.ghostStates[ghost.id] ?? .idle
        let isActivating: Bool = {
            if case .activating = state { return true }
            return false
        }()
        let isFailed: Bool = {
            if case .failed = state { return true }
            return false
        }()

        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill((isSelected || isActivating ? cyanAccent : Color.primary).opacity(0.08))
                    .frame(width: 28, height: 28)
                if isActivating {
                    ProgressView().controlSize(.mini).scaleEffect(0.68)
                } else {
                    Image(systemName: "plus.circle.dashed")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isSelected ? cyanAccent : (isFailed ? Color.orange : Color.secondary))
                }
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(ghost.alias)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary.opacity(isSelected || isHovered ? 0.92 : 0.72))
                    .lineLimit(1)
                Text(ghost.subtitle.isEmpty ? "经 \(ghost.viaDisplayName)" : ghost.subtitle)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 2)

            Image(systemName: "plus")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(isSelected ? cyanAccent : .secondary)
                .frame(width: 18, height: 18)
                .background((isSelected ? cyanAccent : Color.primary).opacity(0.09), in: Circle())
        }
        .padding(.horizontal, 9)
        .frame(width: ghostWidth, height: ghostHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isActivating ? cyanAccent
                        : (isSelected ? cyanAccent.opacity(0.85)
                            : (isFailed ? Color.orange.opacity(0.65)
                                : Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.20))),
                    style: StrokeStyle(lineWidth: (isSelected || isActivating) ? 1.5 : 1.1, dash: [5, 4])
                )
        )
        // Soft ethereal radar mist feel: slightly translucent & softly blurred until hovered/selected
        .opacity(isSelected || isActivating ? 0.96 : (isHovered ? 0.88 : 0.60))
        .blur(radius: (isSelected || isActivating || isHovered) ? 0 : 0.45)
        .scaleEffect(isSelected ? 1.04 : (isHovered ? 1.02 : 0.98))
        .animation(.spring(response: 0.26, dampingFraction: 0.80), value: isSelected)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .help("经由 \(ghost.viaDisplayName) 发现的外围主机 \(ghost.alias) — 点击预览并激活借道")
        .onHover { inside in
            hoverCardId = inside ? ghost.id : (hoverCardId == ghost.id ? nil : hoverCardId)
        }
        .onTapGesture {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                selectedSourceId = nil
                selectedLinkId = nil
                pendingDraft = nil
                selectedGhostId = (selectedGhostId == ghost.id) ? nil : ghost.id
            }
        }
        .position(pos)
    }

    // MARK: - Central Mac Hub Medallion

    @ViewBuilder
    private func centerHubNode(node: SSHNode, pos: CGPoint) -> some View {
        let isSelected = selectedSourceId == node.id
        let isDropTarget = draggingFromId != nil && draggingFromId != node.id && hoveredNodeId == node.id
        let isHovered = hoverCardId == node.id
        let hasActiveToLocal = controller.activeLinks.contains { $0.providerId == node.id }

        VStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (isDropTarget ? emerald : (hasActiveToLocal ? emerald : cyanAccent)).opacity(isDropTarget ? 0.36 : 0.18),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: hubSize * 0.35,
                            endRadius: hubSize * 0.85
                        )
                    )
                    .frame(width: hubSize * 1.48, height: hubSize * 1.48)

                Circle()
                    .fill(.regularMaterial)
                    .frame(width: hubSize, height: hubSize)
                    .overlay(
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(colorScheme == .dark ? 0.12 : 0.55),
                                        Color.clear
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isDropTarget ? emerald : (isSelected ? cyanAccent : Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14)),
                                lineWidth: (isDropTarget || isSelected) ? 2.4 : 1.1
                            )
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 16, y: 6)

                Image(systemName: "laptopcomputer")
                    .font(.system(size: 27, weight: .medium))
                    .foregroundStyle(
                        LinearGradient(
                            colors: isDropTarget ? [emerald, cyanAccent] : [Color.primary, Color.primary.opacity(0.75)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .scaleEffect(isDropTarget ? 1.08 : (isHovered ? 1.03 : 1.0))

                Circle()
                    .fill(emerald)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    .offset(x: hubSize * 0.33, y: hubSize * 0.33)
            }

            VStack(spacing: 1) {
                Text(node.displayName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                Text(node.effectiveUser)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.7)
            )
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.78), value: isDropTarget)
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .help("本机（\(node.effectiveUser)@localhost）— 将任意外围节点拖到此处即可反向连回本机")
        .onHover { inside in
            hoverCardId = inside ? node.id : (hoverCardId == node.id ? nil : hoverCardId)
        }
        .onTapGesture {
            withAnimation(.snappy(duration: 0.22)) {
                handleNodeTap(node)
            }
        }
        .position(pos)
    }

    // MARK: - Orbiting Satellite Node Pill

    @ViewBuilder
    private func satelliteNodeCard(node: SSHNode, pos: CGPoint) -> some View {
        let isSelected = selectedSourceId == node.id
        let isDraggingThis = draggingFromId == node.id
        let isDropTarget = draggingFromId != nil && draggingFromId != node.id && hoveredNodeId == node.id
        let isHovered = hoverCardId == node.id
        let probe = controller.probeStates[node.id] ?? .unknown
        let isActiveEndpoint = controller.activeLinks.contains { $0.consumerId == node.id || $0.providerId == node.id }
        let isMultiHop = !node.proxyJumpChain.isEmpty

        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(
                        isDropTarget ? emerald.opacity(0.20)
                            : (isActiveEndpoint ? emerald.opacity(0.16)
                                : (isMultiHop ? Color.indigo.opacity(0.14) : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)))
                    )
                    .frame(width: 32, height: 32)
                Image(systemName: isMultiHop ? "point.topleft.down.to.point.bottomright.curvepath" : "server.rack")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(
                        isDropTarget ? emerald
                            : (isActiveEndpoint ? emerald
                                : (isMultiHop ? Color.indigo : Color.primary.opacity(0.84)))
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(node.displayName)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    if let badge = node.accessMode.shortBadge {
                        Text(badge)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(cyanAccent)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(cyanAccent.opacity(0.14), in: Capsule())
                    } else {
                        probeBadge(probe)
                    }
                }
                if !node.subtitle.isEmpty {
                    Text(node.subtitle)
                        .font(.system(size: 9.8, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .frame(width: nodeWidth, height: nodeHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(colorScheme == .dark ? 0.08 : 0.42), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .allowsHitTesting(false)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(
                    isDropTarget ? emerald
                        : ((isSelected || isDraggingThis) ? cyanAccent
                            : (node.accessMode.isActivatedGhost ? cyanAccent.opacity(0.35)
                                : (isHovered ? Color.primary.opacity(0.24)
                                    : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10)))),
                    lineWidth: (isDropTarget || isSelected || isDraggingThis) ? 2 : 0.9
                )
        )
        .shadow(
            color: (isDropTarget ? emerald : Color.black).opacity(
                isDropTarget ? 0.28 : (colorScheme == .dark ? 0.30 : (isHovered ? 0.12 : 0.07))
            ),
            radius: isDropTarget ? 14 : (isHovered ? 12 : 8),
            y: isHovered ? 4 : 3
        )
        .scaleEffect(isDropTarget ? 1.05 : (isHovered && draggingFromId == nil ? 1.02 : 1.0))
        .animation(.spring(response: 0.25, dampingFraction: 0.78), value: isDropTarget)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .help(nodeTooltip(node: node, probe: probe))
        .contextMenu {
            Button {
                controller.openNodeTerminal(node: node)
            } label: {
                Label("在终端打开 \(node.displayName)", systemImage: "terminal")
            }
            if node.accessMode.isActivatedGhost {
                Divider()
                Button(role: .destructive) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.84)) {
                        controller.deactivateNode(id: node.id)
                    }
                } label: {
                    Label("取消激活借道", systemImage: "minus.circle")
                }
            }
        }
        .onHover { inside in
            hoverCardId = inside ? node.id : (hoverCardId == node.id ? nil : hoverCardId)
        }
        .onTapGesture {
            withAnimation(.snappy(duration: 0.22)) {
                handleNodeTap(node)
            }
        }
        // Primary drag in world space = draw reverse SSH arc; Option (⌥) + drag = reposition node
        .gesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named("world"))
                .onChanged { value in
                    let isOptionHeld = NSEvent.modifierFlags.contains(.option)
                    if isOptionHeld && draggingFromId == nil {
                        let origin = nodeDragOrigins[node.id] ?? pos
                        if nodeDragOrigins[node.id] == nil {
                            nodeDragOrigins[node.id] = origin
                        }
                        positions[node.id] = CGPoint(
                            x: origin.x + value.translation.width,
                            y: origin.y + value.translation.height
                        )
                        pinnedNodeIds.insert(node.id)
                    } else if nodeDragOrigins[node.id] == nil {
                        selectedSourceId = nil
                        selectedGhostId = nil
                        selectedLinkId = nil
                        pendingDraft = nil
                        draggingFromId = node.id
                        dragPoint = value.location
                        hoveredNodeId = hitTestNode(at: value.location, excluding: node.id)
                    }
                }
                .onEnded { value in
                    if nodeDragOrigins[node.id] != nil {
                        nodeDragOrigins.removeValue(forKey: node.id)
                        return
                    }
                    let target = hitTestNode(at: value.location, excluding: node.id)
                    draggingFromId = nil
                    dragPoint = nil
                    hoveredNodeId = nil
                    if let targetId = target {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            openDraft(consumerId: node.id, providerId: targetId)
                        }
                    }
                }
        )
        .position(pos)
    }

    private func nodeTooltip(node: SSHNode, probe: NodeProbeState) -> String {
        let base: String
        if case .unreachable(let reason) = probe {
            base = "\(node.displayName) · 不可达：\(reason)"
        } else if case .reachable(let ms) = probe {
            base = "\(node.displayName) · SSH 握手 \(ms)ms"
        } else {
            base = "\(node.displayName)（\(node.effectiveUser)@\(node.hostName ?? node.alias):\(node.port)）"
        }
        return "\(base)\n直接拖线到目标建立反向 SSH · 按住 ⌥ 移动位置 · 右键可进终端或管理"
    }

    @ViewBuilder
    private func probeBadge(_ state: NodeProbeState) -> some View {
        switch state {
        case .unknown:
            EmptyView()
        case .probing:
            ProgressView().controlSize(.mini).scaleEffect(0.55)
        case .reachable(let rtt):
            Text("\(rtt)ms")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(emerald)
        case .unreachable:
            Circle().fill(Color.red.opacity(0.88)).frame(width: 6, height: 6)
        }
    }

    // MARK: - Midpoint Arc Pill

    @ViewBuilder
    private func arcPill(link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        let isSelected = selectedLinkId == link.id
        let tint: Color = {
            switch link.state {
            case .active: return low ? .orange : emerald
            case .connecting: return cyanAccent
            case .failed: return .red
            case .stopping: return .gray
            }
        }()

        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                pendingDraft = nil
                selectedSourceId = nil
                selectedGhostId = nil
                selectedLinkId = (selectedLinkId == link.id) ? nil : link.id
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6)
                if let port = link.remotePort, link.state == .active {
                    if link.agentMode?.isActive == true {
                        Image(systemName: "key.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                    Text(":\(port) · \(link.formattedRemaining(at: nowMono))")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                } else if case .connecting = link.state {
                    Text("建立中…")
                        .font(.system(size: 10.5, weight: .medium))
                } else if case .failed = link.state {
                    Text("失败")
                        .font(.system(size: 10.5, weight: .semibold))
                } else {
                    Text("断开中")
                        .font(.system(size: 10.5))
                }
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 4.5)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(isSelected ? 0.95 : 0.45), lineWidth: isSelected ? 1.6 : 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 7, y: 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Floating Apple Dock

    @ViewBuilder
    private func bottomFloatingDock(nowMono: ContinuousClock.Instant) -> some View {
        if let fromId = draggingFromId,
           let fromNode = controller.topology.node(id: fromId),
           let targetId = hoveredNodeId,
           let targetNode = controller.topology.node(id: targetId) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(emerald)
                Text("松手建立：")
                    .foregroundStyle(.secondary)
                Text(fromNode.displayName)
                    .fontWeight(.semibold)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(emerald)
                Text(targetNode.displayName)
                    .fontWeight(.semibold)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(emerald.opacity(0.45), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.14), radius: 12, y: 4)
            .transition(.scale(scale: 0.95).combined(with: .opacity))
        } else if let gid = selectedGhostId,
                  let ghost = controller.ghostHosts.first(where: { $0.id == gid }) {
            ghostActivationCard(ghost: ghost)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let draft = pendingDraft,
                  let consumer = controller.topology.node(id: draft.consumerId),
                  let provider = controller.topology.node(id: draft.providerId) {
            draftCard(draft: draft, consumer: consumer, provider: provider)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let selId = selectedLinkId,
                  let link = controller.links.first(where: { $0.id == selId }) {
            inspectorCard(link: link, nowMono: nowMono)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else {
            HStack(spacing: 7) {
                if let srcId = selectedSourceId, let src = controller.topology.node(id: srcId) {
                    Circle().fill(cyanAccent).frame(width: 6, height: 6)
                    Text("已选「\(src.displayName)」— 再点击目标节点建立反向 SSH（Esc 取消）")
                        .foregroundStyle(.primary)
                } else if controller.topology.nodes.count <= 1 {
                    Image(systemName: "doc.text.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text("未在 ~/.ssh/config 发现远程 Host，配置后点击右上角「刷新」")
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "hand.draw")
                        .foregroundStyle(.secondary)
                    Text("拖节点连线 · 拖空白处移动画布 · 点「发现外围」扫描可激活借道机")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.7)
            )
        }
    }

    private func ghostActivationCard(ghost: DiscoveredGhostHost) -> some View {
        let state = controller.ghostStates[ghost.id] ?? .idle
        let isActivating: Bool = {
            if case .activating = state { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(cyanAccent)
                    Text("外围可激活借道机")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(cyanAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(cyanAccent.opacity(0.14), in: Capsule())

                    Text(ghost.alias)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))

                    Text("经由 \(ghost.viaDisplayName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    if !ghost.subtitle.isEmpty {
                        Text("· \(ghost.subtitle)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 6)

                Toggle(isOn: $persistActivatedToConfig) {
                    Text("同步到 ~/.ssh/retunnel.conf")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .disabled(isActivating)

                Button("隐藏") {
                    withAnimation(.snappy(duration: 0.2)) {
                        controller.dismissGhostHost(id: ghost.id)
                        selectedGhostId = nil
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isActivating)

                Button {
                    controller.activateGhostHost(ghost, persistToConfig: persistActivatedToConfig)
                } label: {
                    HStack(spacing: 5) {
                        if isActivating {
                            ProgressView().controlSize(.mini).scaleEffect(0.75)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10.5))
                        }
                        Text(isActivating ? "探活激活中…" : "激活借道")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(
                        LinearGradient(colors: [cyanAccent, emerald], startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(isActivating)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        selectedGhostId = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
            }

            if case .failed(let reason) = state {
                Text("激活未通过：\(reason)")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            } else {
                Text("激活后将自动通过 \(ghost.viaDisplayName) 验证连通并点亮为实体节点，可直接拖线建反向通道或右键打开终端（默认仅内存生效，0 改动本地配置）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 850)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(cyanAccent.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 20, y: 8)
    }

    private func draftCard(draft: PendingDraft, consumer: SSHNode, provider: SSHNode) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 6) {
                    Text(consumer.displayName)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())

                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(emerald)

                    Text(provider.displayName)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(emerald.opacity(0.14), in: Capsule())
                        .foregroundStyle(emerald)

                    if !provider.isLocal {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                pendingDraft = PendingDraft(consumerId: provider.id, providerId: consumer.id, ttl: draft.ttl)
                            }
                        } label: {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(5)
                                .background(Color.primary.opacity(0.06), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("对调方向")
                    }
                }

                Text("在 \(consumer.displayName) 映射临时回环端口与单密钥免密通道 · 私钥永不离开本机 · 0 残留")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Picker("", selection: Binding(
                get: { draft.ttl },
                set: { pendingDraft?.ttl = $0 }
            )) {
                ForEach(RelayTTL.allCases) { ttl in
                    Text(ttl.label).tag(ttl)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 172)

            Button("取消") {
                withAnimation(.snappy(duration: 0.2)) {
                    pendingDraft = nil
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)

            Button {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    let createdId = controller.createRelay(consumerId: consumer.id, providerId: provider.id, ttl: draft.ttl)
                    pendingDraft = nil
                    selectedLinkId = createdId
                }
            } label: {
                Text("建立反向 SSH")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        LinearGradient(colors: [emerald, cyanAccent], startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 820)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(emerald.opacity(0.32), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 20, y: 8)
    }

    private func inspectorCard(link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(link.state == .active ? (link.isLowTTL(at: nowMono) ? Color.orange : emerald) : (link.state.isLive ? cyanAccent : Color.red))
                    .frame(width: 7.5, height: 7.5)

                HStack(spacing: 5) {
                    Text(link.consumerName)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(link.state == .active ? emerald : .secondary)
                    Text(link.providerName)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                }

                if let mode = link.agentMode, link.state == .active {
                    HStack(spacing: 4) {
                        Image(systemName: mode.isActive ? "key.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                        Text(mode.badgeText)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background((mode.isActive ? emerald : Color.orange).opacity(0.14), in: Capsule())
                    .foregroundStyle(mode.isActive ? emerald : Color.orange)
                }

                if link.state == .active {
                    Text("已自动复制")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(cyanAccent.opacity(0.14), in: Capsule())
                        .foregroundStyle(cyanAccent)

                    Text("剩余 \(link.formattedRemaining(at: nowMono))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(link.isLowTTL(at: nowMono) ? Color.orange : Color.secondary)
                }

                Spacer()

                if link.state == .active {
                    Button {
                        controller.openConsumerTerminal(for: link)
                    } label: {
                        Label("在终端打开 \(link.consumerName)", systemImage: "terminal")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(emerald)
                    .controlSize(.small)

                    Button("+30m") {
                        controller.extend(linkId: link.id, by: 1800)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if case .failed = link.state {
                    Button("重试 (\(link.requestedTTL.label))") {
                        let cid = link.consumerId
                        let pid = link.providerId
                        let ttl = link.requestedTTL
                        selectedLinkId = controller.createRelay(consumerId: cid, providerId: pid, ttl: ttl)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("清除") {
                        controller.dismissFailed(linkId: link.id)
                        selectedLinkId = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("断开", role: .destructive) {
                        withAnimation(.snappy(duration: 0.2)) {
                            controller.disconnect(linkId: link.id)
                            selectedLinkId = nil
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                }

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        selectedLinkId = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("收起面板（通道继续保持连接）")
            }

            if case .failed(let reason) = link.state {
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            } else if let cmd = link.sshCommand, let scpCmd = link.scpCommand {
                HStack(spacing: 6) {
                    Text("下一步：")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(emerald)
                    Text("去")
                        .foregroundStyle(.secondary)
                    Text(link.consumerName)
                        .fontWeight(.semibold)
                    Text("的终端里粘贴回车，即可\(link.agentMode?.isActive == true ? "免密" : "")连入")
                        .foregroundStyle(.secondary)
                    Text(link.providerName)
                        .fontWeight(.semibold)
                    Text("（也可以直接交给 \(link.consumerName) 里的 Agent 使用）")
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .font(.system(size: 11.5))

                HStack(spacing: 8) {
                    Text(cmd)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.90))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Spacer(minLength: 6)

                    Button {
                        copy(cmd, tag: "ssh-\(link.id)")
                    } label: {
                        Label(copiedTag == "ssh-\(link.id)" ? "已复制" : "复制 SSH", systemImage: copiedTag == "ssh-\(link.id)" ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(copiedTag == "scp-\(link.id)" ? "已复制 ✓" : "复制 SCP") {
                        copy(scpCmd, tag: "scp-\(link.id)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else if case .connecting(let stage) = link.state {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(stage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("连通后将自动复制免密命令")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: 850)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    (link.state == .active ? emerald.opacity(0.32) : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10)),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 20, y: 8)
    }

    // MARK: - Interaction & Geometry Helpers

    private func handleNodeTap(_ node: SSHNode) {
        selectedLinkId = nil
        selectedGhostId = nil
        if let srcId = selectedSourceId {
            if srcId == node.id {
                selectedSourceId = nil
                return
            }
            if srcId == SSHNode.localNodeID && !node.isLocal {
                selectedSourceId = nil
                openDraft(consumerId: node.id, providerId: SSHNode.localNodeID)
            } else {
                selectedSourceId = nil
                openDraft(consumerId: srcId, providerId: node.id)
            }
        } else {
            pendingDraft = nil
            selectedSourceId = node.id
        }
    }

    private func openDraft(consumerId: String, providerId: String) {
        guard consumerId != providerId else { return }
        selectedSourceId = nil
        selectedGhostId = nil
        selectedLinkId = nil
        if consumerId == SSHNode.localNodeID {
            pendingDraft = PendingDraft(consumerId: providerId, providerId: SSHNode.localNodeID, ttl: .min30)
        } else {
            pendingDraft = PendingDraft(consumerId: consumerId, providerId: providerId, ttl: .min30)
        }
    }

    private func hitTestNode(at pt: CGPoint, excluding: String) -> String? {
        for node in controller.topology.nodes.reversed() where node.id != excluding {
            guard let pos = positions[node.id] else { continue }
            if node.isLocal {
                let d = hypot(pt.x - pos.x, pt.y - pos.y)
                if d <= hubSize * 0.72 {
                    return node.id
                }
            } else {
                let rect = CGRect(
                    x: pos.x - nodeWidth / 2 - 10,
                    y: pos.y - nodeHeight / 2 - 10,
                    width: nodeWidth + 20,
                    height: nodeHeight + 20
                )
                if rect.contains(pt) {
                    return node.id
                }
            }
        }
        return nil
    }

    private static let arcLift: CGFloat = 54

    private func arcControlPoint(from: CGPoint, to: CGPoint, lift: CGFloat) -> CGPoint {
        let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
        let dx = to.x - from.x
        let dy = to.y - from.y
        let len = max(1, hypot(dx, dy))
        let nx = -dy / len
        let ny = dx / len
        return CGPoint(x: mid.x + nx * lift, y: mid.y + ny * lift)
    }

    private func arcMidpoint(from: CGPoint, to: CGPoint, lift: CGFloat) -> CGPoint {
        let c = arcControlPoint(from: from, to: to, lift: lift)
        return CGPoint(
            x: 0.25 * from.x + 0.5 * c.x + 0.25 * to.x,
            y: 0.25 * from.y + 0.5 * c.y + 0.25 * to.y
        )
    }

    private func trimPoint(from: CGPoint, toward: CGPoint, nodeId: String, extraGap: CGFloat = 3) -> CGPoint {
        let dx = toward.x - from.x
        let dy = toward.y - from.y
        let len = hypot(dx, dy)
        guard len > 1 else { return from }
        let ux = dx / len
        let uy = dy / len

        if nodeId == SSHNode.localNodeID {
            let r = hubSize / 2 + extraGap
            return CGPoint(x: from.x + ux * r, y: from.y + uy * r)
        }
        return trimRectPoint(from: from, toward: toward, width: nodeWidth, height: nodeHeight, extraGap: extraGap)
    }

    private func trimRectPoint(from: CGPoint, toward: CGPoint, width: CGFloat, height: CGFloat, extraGap: CGFloat) -> CGPoint {
        let dx = toward.x - from.x
        let dy = toward.y - from.y
        let len = hypot(dx, dy)
        guard len > 1 else { return from }
        let ux = dx / len
        let uy = dy / len
        let hw = width / 2 + extraGap
        let hh = height / 2 + extraGap
        let tx = abs(ux) > 0.001 ? hw / abs(ux) : .greatestFiniteMagnitude
        let ty = abs(uy) > 0.001 ? hh / abs(uy) : .greatestFiniteMagnitude
        let t = min(tx, ty)
        return CGPoint(x: from.x + ux * t, y: from.y + uy * t)
    }

    private func arrowheadPath(tip: CGPoint, control: CGPoint, length: CGFloat, halfWidth: CGFloat) -> Path {
        let dx = tip.x - control.x
        let dy = tip.y - control.y
        let len = max(1, hypot(dx, dy))
        let ux = dx / len
        let uy = dy / len
        let px = -uy
        let py = ux
        let base = CGPoint(x: tip.x - ux * length, y: tip.y - uy * length)
        var p = Path()
        p.move(to: tip)
        p.addLine(to: CGPoint(x: base.x + px * halfWidth, y: base.y + py * halfWidth))
        p.addLine(to: CGPoint(x: base.x - px * halfWidth, y: base.y - py * halfWidth))
        p.closeSubpath()
        return p
    }

    // MARK: - Radial Concentric Layout Engine (with Outer Ghost Orbit)

    private func canvasCenter(for size: CGSize) -> CGPoint {
        CGPoint(x: size.width * 0.5, y: size.height * 0.49)
    }

    private func orbitalRadii(for size: CGSize) -> (r1: CGSize, r2: CGSize, r3: CGSize) {
        let usableW = max(260, size.width - nodeWidth - 76)
        let usableH = max(220, size.height - nodeHeight - 170)
        let hasOuter = depths.values.contains { $0 >= 2 } || !controller.ghostHosts.isEmpty
        let r1Scale: CGFloat = hasOuter ? 0.28 : 0.37
        let r1 = CGSize(
            width: min(max(135, usableW * r1Scale), hasOuter ? 240 : 320),
            height: min(max(105, usableH * r1Scale), hasOuter ? 168 : 220)
        )
        let r2 = CGSize(
            width: max(r1.width + 135, usableW * 0.47),
            height: max(r1.height + 98, usableH * 0.46)
        )
        let r3 = CGSize(
            width: r2.width + 150,
            height: r2.height + 110
        )
        return (r1, r2, r3)
    }

    private func recomputeRadialLayout(in size: CGSize, force: Bool) {
        let nodes = controller.topology.nodes
        guard !nodes.isEmpty else { return }

        let localID = SSHNode.localNodeID
        var childrenByParent: [String: [String]] = [:]
        var parentByNode: [String: String] = [:]
        for e in controller.topology.staticEdges {
            childrenByParent[e.from, default: []].append(e.to)
            if parentByNode[e.to] == nil {
                parentByNode[e.to] = e.from
            }
        }

        var depthMap: [String: Int] = [localID: 0]
        var queue = [localID]
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            let d = depthMap[cur] ?? 0
            for nxt in childrenByParent[cur] ?? [] where depthMap[nxt] == nil {
                depthMap[nxt] = d + 1
                queue.append(nxt)
            }
        }
        for n in nodes where depthMap[n.id] == nil {
            depthMap[n.id] = 1
            childrenByParent[localID, default: []].append(n.id)
            parentByNode[n.id] = localID
        }
        depths = depthMap

        let center = canvasCenter(for: size)
        let radii = orbitalRadii(for: size)
        var next = force ? [:] : positions
        next[localID] = center

        func weight(of id: String, visited: Set<String> = []) -> CGFloat {
            if visited.contains(id) { return 1 }
            let kids = (childrenByParent[id] ?? []).filter { (depthMap[$0] ?? 1) > (depthMap[id] ?? 0) }
            if kids.isEmpty { return 1 }
            var v = visited
            v.insert(id)
            return max(1.2, kids.reduce(0) { $0 + weight(of: $1, visited: v) })
        }

        let ring1 = nodes.filter { !$0.isLocal && (depthMap[$0.id] ?? 1) == 1 }
        let totalWeight = max(1, ring1.reduce(CGFloat(0)) { $0 + weight(of: $1.id) })

        let startAngle: CGFloat = {
            switch ring1.count {
            case 1: return 0
            case 2: return 0
            case 3: return -.pi / 2
            case 4: return -.pi / 4
            default: return -.pi / 2
            }
        }()

        var angleByNode: [String: CGFloat] = [:]
        var cursor = startAngle
        for node in ring1 {
            let w = weight(of: node.id)
            let span = (2 * .pi) * (w / totalWeight)
            let theta = cursor + span / 2
            angleByNode[node.id] = theta
            if force || !pinnedNodeIds.contains(node.id) || next[node.id] == nil {
                next[node.id] = CGPoint(
                    x: center.x + cos(theta) * radii.r1.width,
                    y: center.y + sin(theta) * radii.r1.height
                )
            }
            cursor += span
        }

        let outerNodes = nodes.filter { (depthMap[$0.id] ?? 0) >= 2 }
        var groupedByParent: [String: [SSHNode]] = [:]
        for n in outerNodes {
            let p = parentByNode[n.id] ?? localID
            groupedByParent[p, default: []].append(n)
        }

        for (parentId, group) in groupedByParent {
            let parentAngle = angleByNode[parentId] ?? 0
            let spread: CGFloat = min(0.65, max(0.34, 0.36 * CGFloat(group.count - 1)))
            for (idx, node) in group.enumerated() {
                let offset: CGFloat = group.count == 1
                    ? 0
                    : -spread / 2 + spread * CGFloat(idx) / CGFloat(max(1, group.count - 1))
                let theta = parentAngle + offset
                angleByNode[node.id] = theta
                if force || !pinnedNodeIds.contains(node.id) || next[node.id] == nil {
                    let d = CGFloat(min(3, depthMap[node.id] ?? 2))
                    let extra = d > 2 ? CGFloat(1.12) : CGFloat(1.0)
                    next[node.id] = CGPoint(
                        x: center.x + cos(theta) * radii.r2.width * extra,
                        y: center.y + sin(theta) * radii.r2.height * extra
                    )
                }
            }
        }

        positions = next
        recomputeGhostPositions(in: size)
    }

    private func recomputeGhostPositions(in size: CGSize) {
        let ghosts = controller.ghostHosts
        guard !ghosts.isEmpty else {
            ghostPositions = [:]
            return
        }
        let center = canvasCenter(for: size)
        let radii = orbitalRadii(for: size)
        let hasSolidOuter = depths.values.contains { $0 >= 2 }

        var byParent: [String: [DiscoveredGhostHost]] = [:]
        for g in ghosts {
            byParent[g.viaNodeId, default: []].append(g)
        }

        var nextGhosts: [String: CGPoint] = [:]
        for (parentId, group) in byParent {
            let parentPos = positions[parentId] ?? center
            let parentDepth = depths[parentId] ?? 1
            let baseAngle = atan2(parentPos.y - center.y, parentPos.x - center.x)
            let orbit = (parentDepth >= 2 || hasSolidOuter) ? radii.r3 : radii.r2
            let spread: CGFloat = min(0.88, max(0.36, 0.34 * CGFloat(group.count - 1)))

            for (idx, ghost) in group.enumerated() {
                let offset: CGFloat = group.count == 1
                    ? 0
                    : -spread / 2 + spread * CGFloat(idx) / CGFloat(max(1, group.count - 1))
                let theta = baseAngle + offset
                nextGhosts[ghost.id] = CGPoint(
                    x: center.x + cos(theta) * orbit.width,
                    y: center.y + sin(theta) * orbit.height
                )
            }
        }
        ghostPositions = nextGhosts
    }

    private func copy(_ value: String, tag: String) {
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.setString(value, forType: .string)
        guard ok else { return }
        copiedTag = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedTag == tag { copiedTag = nil }
        }
    }
}
