import AppKit
import SwiftUI
import RetunnelCore

private struct PendingDraft: Equatable {
    var consumerId: String
    var providerId: String
    var ttl: RelayTTL = .min30
}

private struct LayoutNode: Identifiable {
    let id: String
    let label: String
    let subtitle: String
    let iconName: String
    let isLocal: Bool
    let isGhost: Bool
    let isMultiHop: Bool
    let isActivatedGhost: Bool
    let shortBadge: String?
    let ring: Int
    let parentId: String?
    let w: CGFloat
    let h: CGFloat
    var cx: CGFloat
    var cy: CGFloat

    var x: CGFloat { cx - w / 2 }
    var y: CGFloat { cy - h / 2 }
}

private struct OrbitRing: Identifiable {
    let id: String
    var cx: CGFloat
    var cy: CGFloat
    let rx: CGFloat
    let ry: CGFloat
    let primary: Bool
}

private struct CubicArc {
    let sx: CGFloat
    let sy: CGFloat
    let c1x: CGFloat
    let c1y: CGFloat
    let c2x: CGFloat
    let c2y: CGFloat
    let ex: CGFloat
    let ey: CGFloat
    let mid: CGPoint

    var path: Path {
        var p = Path()
        p.move(to: CGPoint(x: sx, y: sy))
        p.addCurve(
            to: CGPoint(x: ex, y: ey),
            control1: CGPoint(x: c1x, y: c1y),
            control2: CGPoint(x: c2x, y: c2y)
        )
        return p
    }
}

private struct ComputedGraph {
    let nodes: [LayoutNode]
    let byId: [String: LayoutNode]
    let orbitRings: [OrbitRing]
    let structuralEdges: [(from: LayoutNode, to: LayoutNode, isGhost: Bool)]
}

struct TopologyCanvasView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    // Viewport pan & zoom
    @State private var panOffset: CGSize = .zero
    @State private var activePanDelta: CGSize = .zero
    @State private var zoomScale: CGFloat = 1.0
    @State private var activeMagnify: CGFloat = 1.0

    // Interaction state
    @State private var selectedSourceId: String?
    @State private var selectedGhostId: String?
    @State private var persistActivatedToConfig: Bool = false
    @State private var draggingFromId: String?
    @State private var dragPoint: CGPoint?
    @State private var hoverNodeId: String?
    @State private var hoverLinkId: String?
    @State private var pendingDraft: PendingDraft?
    @State private var selectedLinkId: String?
    @State private var copiedTag: String?

    private let hubW: CGFloat = 164
    private let hubH: CGFloat = 52
    private let nodeW: CGFloat = 154
    private let nodeH: CGFloat = 48
    private let ghostW: CGFloat = 148
    private let ghostH: CGFloat = 44

    // Anytime calm semantic palette
    private var canvasBg: Color {
        colorScheme == .dark
            ? Color(red: 0.086, green: 0.094, blue: 0.114)
            : Color(red: 0.949, green: 0.955, blue: 0.967)
    }
    private var chromeBg: Color {
        colorScheme == .dark
            ? Color(red: 0.110, green: 0.118, blue: 0.141)
            : Color(red: 0.980, green: 0.984, blue: 0.990)
    }
    private var cardBgDefault: Color {
        colorScheme == .dark
            ? Color(red: 0.137, green: 0.149, blue: 0.176)
            : Color.white
    }
    private var borderSubtle: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.09)
            : Color.black.opacity(0.09)
    }
    private var doneColor: Color { Color(red: 0.18, green: 0.78, blue: 0.52) }
    private var cyanColor: Color { Color(red: 0.24, green: 0.68, blue: 0.92) }
    private var accentColor: Color { Color.accentColor }

    private var effectivePan: CGSize {
        CGSize(
            width: panOffset.width + activePanDelta.width,
            height: panOffset.height + activePanDelta.height
        )
    }

    private var effectiveScale: CGFloat {
        min(1.50, max(0.60, zoomScale * activeMagnify))
    }

    private var isPannedOrZoomed: Bool {
        abs(panOffset.width) > 2 || abs(panOffset.height) > 2 || abs(zoomScale - 1.0) > 0.02
    }

    private var activeLinkFrom: String? {
        draggingFromId ?? selectedSourceId
    }

    var body: some View {
        let _ = controller.displayTick
        let nowMono = ContinuousClock.now
        let hasConnecting = controller.links.contains {
            if case .connecting = $0.state { return true }
            return false
        }

        VStack(spacing: 0) {
            // 1. Clean 46px Anytime-style architectural header bar (flush with traffic lights)
            headerBar

            Rectangle()
                .fill(borderSubtle)
                .frame(height: 1)

            // 2. Main flush spatial canvas (automatically resizes when bottom sheet opens — never covers nodes!)
            GeometryReader { geo in
                let graph = buildStarOfStarsGraph(in: geo.size)
                let focalId = activeLinkFrom ?? hoverNodeId ?? selectedGhostId

                ZStack {
                    // Calm solid architectural backdrop + empty-canvas pan catcher
                    canvasBg
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            resetCamera()
                        }
                        .onTapGesture {
                            withAnimation(.snappy(duration: 0.18)) {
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

                    // Pannable & Zoomable World Space
                    ZStack {
                        // Layer 0: Whisper-quiet concentric orbital rings (center hub + multi-child jump hubs)
                        orbitRingsLayer(graph.orbitRings)

                        // Layer 1: Structural forward spokes + faint dashed outer ghost spokes (with Hover Focus Illumination!)
                        structuralEdgesLayer(graph: graph, focalId: focalId)

                        // Layer 2: Active reverse SSH obstacle-aware dashed Bezier arcs + arrowheads
                        reverseArcsLayer(graph: graph, nowMono: nowMono)

                        // Layer 2b: Lightweight animated dash only while a relay is handshaking
                        if hasConnecting && !reduceMotion {
                            connectingArcsLayer(graph: graph)
                        }

                        // Layer 2c: Draft preview dashed arc (shows exact route before you click submit!)
                        if let draft = pendingDraft,
                           let from = graph.byId[draft.consumerId],
                           let to = graph.byId[draft.providerId] {
                            draftPreviewArcLayer(from: from, to: to, allNodes: graph.nodes)
                        }

                        // Layer 3: Live elastic rubber-band drag wire
                        if let fromId = draggingFromId, let from = graph.byId[fromId], let cursor = dragPoint {
                            liveRubberBandLayer(from: from, cursor: cursor, graph: graph)
                        }

                        // Layer 4: Outer dashed/blurred ghost cards
                        ForEach(controller.ghostHosts) { ghost in
                            if let ln = graph.byId[ghost.id] {
                                ghostNodeCard(ghost: ghost, layout: ln, focalId: focalId)
                            }
                        }

                        // Layer 5: Unified architectural solid node cards (This Mac hub + SSH hosts)
                        ForEach(controller.topology.nodes) { node in
                            if let ln = graph.byId[node.id] {
                                solidNodeCard(node: node, layout: ln, graph: graph)
                            }
                        }

                        // Layer 6: Clean midpoint pills on active reverse arcs (obstacle-aware positions)
                        ForEach(Array(controller.links.enumerated()), id: \.element.id) { idx, link in
                            if let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] {
                                let arc = computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                                arcMidpointPill(link: link, nowMono: nowMono)
                                    .position(arc.mid)
                            }
                        }
                    }
                    .coordinateSpace(name: "world")
                    .scaleEffect(effectiveScale, anchor: .center)
                    .offset(effectivePan)

                    // Bottom-left quiet Legend (only shown when no bottom sheet is open)
                    if !hasBottomSheet {
                        VStack {
                            Spacer()
                            HStack {
                                legendStrip
                                Spacer()
                            }
                            .padding(.leading, 16)
                            .padding(.bottom, 12)
                        }
                        .allowsHitTesting(false)
                    }

                    // Bottom-right dismissible notice pill (Anytime-style whisper toast)
                    if let notice = controller.lastNotice {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                noticePill(notice)
                            }
                            .padding(.trailing, 14)
                            .padding(.bottom, 10)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .clipped()
                .coordinateSpace(name: "viewport")
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in activeMagnify = value }
                        .onEnded { value in
                            zoomScale = min(1.50, max(0.60, zoomScale * value))
                            activeMagnify = 1.0
                        }
                )
            }

            // 3. Docked Architectural Bottom Sheet (Draft / Active Link / Ghost Activation)
            if hasBottomSheet {
                Rectangle()
                    .fill(borderSubtle)
                    .frame(height: 1)

                bottomDockedSheet(nowMono: nowMono)
                    .background(chromeBg)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(chromeBg)
        .ignoresSafeArea(.container, edges: .top)
        .onExitCommand {
            withAnimation(.snappy(duration: 0.18)) {
                clearTransientSelection()
            }
        }
        .onKeyPress("0") {
            resetCamera()
            return .handled
        }
    }

    private var hasBottomSheet: Bool {
        if pendingDraft != nil { return true }
        if let sid = selectedLinkId, controller.links.contains(where: { $0.id == sid }) { return true }
        if let gid = selectedGhostId, controller.ghostHosts.contains(where: { $0.id == gid }) { return true }
        return false
    }

    private func clearTransientSelection() {
        selectedSourceId = nil
        selectedGhostId = nil
        selectedLinkId = nil
        pendingDraft = nil
        draggingFromId = nil
        dragPoint = nil
        hoverNodeId = nil
    }

    private func resetCamera() {
        withAnimation(.spring(response: 0.36, dampingFraction: 0.85)) {
            panOffset = .zero
            activePanDelta = .zero
            zoomScale = 1.0
            activeMagnify = 1.0
        }
    }

    // MARK: - 1. Anytime-Style 46px Unified Header Bar

    private var headerBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(accentColor)

            Text("Retunnel 拓扑")
                .font(.system(size: 13, weight: .semibold))

            // Compact inline status pill
            HStack(spacing: 5) {
                Circle()
                    .fill(!controller.activeLinks.isEmpty ? doneColor : (!controller.ghostHosts.isEmpty ? cyanColor : Color.secondary.opacity(0.5)))
                    .frame(width: 5.5, height: 5.5)
                Text(headerStatusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.055), in: Capsule())

            Spacer(minLength: 8)

            // Whisper contextual hint (lights up on hover or active linking)
            Text(headerHintText)
                .font(.system(size: 11))
                .foregroundStyle(activeLinkFrom != nil ? accentColor : Color.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)

            // Minimal ghost toolbar controls
            HStack(spacing: 5) {
                if let rel = updater.state.availableRelease {
                    Button {
                        Task {
                            await updater.downloadAndInstall(release: rel) {
                                await controller.shutdownAllForQuit()
                            }
                        }
                    } label: {
                        Text("升级 v\(rel.version)")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(accentColor)
                    }
                    .buttonStyle(.plain)
                }

                headerGhostButton(
                    title: controller.isDiscovering ? "扫描中" : "发现外围",
                    icon: "antenna.radiowaves.left.and.right",
                    spinning: controller.isDiscovering,
                    disabled: controller.isDiscovering
                ) {
                    controller.discoverOuterHosts(silentIfEmpty: false)
                }

                headerGhostButton(
                    title: controller.isProbing ? "探测中" : "测连通",
                    icon: "waveform.path.ecg",
                    spinning: controller.isProbing,
                    disabled: controller.isProbing
                ) {
                    controller.probeAllNodes()
                }

                headerGhostButton(title: "刷新", icon: "arrow.clockwise") {
                    controller.reloadConfig()
                    resetCamera()
                }

                if isPannedOrZoomed {
                    headerGhostButton(title: "归位", icon: "scope") {
                        resetCamera()
                    }
                }

                if !controller.activeLinks.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            controller.killAll()
                            selectedLinkId = nil
                        }
                    } label: {
                        Text("全部断开")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 78) // Clear macOS traffic lights cleanly
        .padding(.trailing, 14)
        .frame(height: 46)
        .background(chromeBg)
    }

    private var headerStatusText: String {
        let hostCount = max(0, controller.topology.nodes.count - 1)
        var parts = ["\(hostCount) 台主机"]
        if !controller.activeLinks.isEmpty {
            parts.append("\(controller.activeLinks.count) 条反向 SSH")
        }
        if !controller.ghostHosts.isEmpty {
            parts.append("+\(controller.ghostHosts.count) 可激活")
        }
        return parts.joined(separator: " · ")
    }

    private var headerHintText: String {
        if let srcId = activeLinkFrom, let src = controller.topology.node(id: srcId) {
            return "正在从 \(src.displayName) 连线 · 拖向目标节点（Esc 取消）"
        }
        if let gid = hoverNodeId, let ghost = controller.ghostHosts.first(where: { $0.id == gid }) {
            return "外围主机 \(ghost.alias)（经 \(ghost.viaDisplayName)）· 点击即可激活借道"
        }
        if let hid = hoverNodeId, let node = controller.topology.node(id: hid) {
            let childrenCount = controller.topology.staticEdges.filter { $0.from == hid }.count
                + controller.ghostHosts.filter { $0.viaNodeId == hid }.count
            if childrenCount > 0 {
                return "\(node.displayName) 下游 \(childrenCount) 台 · 拖曳拉线建立免密反向 SSH"
            }
            return "\(node.displayName) · 拖曳拉线到目标节点建立免密反向 SSH"
        }
        return "拖节点连线建立免密反向 SSH · 拖空白平移画布"
    }

    private func headerGhostButton(
        title: String,
        icon: String,
        spinning: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.68)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(disabled ? .tertiary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(borderSubtle, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - 2. Canvas Layers (Orbits, Edges, Hover Illumination, Obstacle-Aware Arcs)

    private func orbitRingsLayer(_ rings: [OrbitRing]) -> some View {
        Canvas { ctx, _ in
            for ring in rings {
                let rect = CGRect(
                    x: ring.cx - ring.rx,
                    y: ring.cy - ring.ry,
                    width: ring.rx * 2,
                    height: ring.ry * 2
                )
                let opacity = ring.primary
                    ? (colorScheme == .dark ? 0.08 : 0.09)
                    : (colorScheme == .dark ? 0.055 : 0.065)
                ctx.stroke(
                    Path(ellipseIn: rect),
                    with: .color(Color.primary.opacity(opacity)),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 6])
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func structuralEdgesLayer(graph: ComputedGraph, focalId: String?) -> some View {
        Canvas { ctx, _ in
            let structNormal = Color.primary.opacity(colorScheme == .dark ? 0.19 : 0.22)
            let structMuted = Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.07)
            let ghostNormal = Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.16)

            for edge in graph.structuralEdges {
                let arc = computeRadialArc(from: edge.from, to: edge.to, lift: 0, endPad: edge.isGhost ? 5 : 6)
                let isFocalOut = focalId != nil && (edge.from.id == focalId || (edge.isGhost && edge.to.id == focalId))
                let isSelectedGhostEdge = edge.isGhost && selectedGhostId == edge.to.id
                let isLit = isFocalOut || isSelectedGhostEdge

                let col: Color
                if edge.isGhost {
                    col = isLit ? cyanColor.opacity(0.75) : (focalId != nil ? structMuted : ghostNormal)
                } else {
                    col = isLit ? accentColor : (focalId != nil ? structMuted : structNormal)
                }

                let style: StrokeStyle = edge.isGhost
                    ? StrokeStyle(lineWidth: isLit ? 1.5 : 1.1, lineCap: .round, dash: [4, 5])
                    : StrokeStyle(lineWidth: isLit ? 1.85 : 1.3, lineCap: .round)

                ctx.stroke(arc.path, with: .color(col), style: style)
                if !edge.isGhost {
                    ctx.fill(
                        arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: isLit ? 7 : 6, halfW: isLit ? 3.5 : 3.0),
                        with: .color(col)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func reverseArcsLayer(graph: ComputedGraph, nowMono: ContinuousClock.Instant) -> some View {
        Canvas { ctx, _ in
            for (idx, link) in controller.links.enumerated() {
                if case .connecting = link.state, !reduceMotion { continue }
                guard let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] else { continue }
                let arc = computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                let isSelected = selectedLinkId == link.id
                let isHovered = hoverLinkId == link.id
                let low = link.isLowTTL(at: nowMono)

                let tone: Color = {
                    if isSelected { return accentColor }
                    switch link.state {
                    case .active: return low ? .orange : doneColor
                    case .connecting: return cyanColor
                    case .failed: return .red
                    case .stopping: return .gray
                    }
                }()

                ctx.stroke(
                    arc.path,
                    with: .color(tone),
                    style: StrokeStyle(lineWidth: (isSelected || isHovered) ? 2.4 : 1.9, lineCap: .round, dash: [6, 4])
                )
                ctx.fill(
                    arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                    with: .color(tone)
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func connectingArcsLayer(graph: ComputedGraph) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10.0) * 30.0)
            Canvas { ctx, _ in
                for (idx, link) in controller.links.enumerated() {
                    guard case .connecting = link.state else { continue }
                    guard let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] else { continue }
                    let arc = computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                    ctx.stroke(
                        arc.path,
                        with: .color(cyanColor),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [6, 4], dashPhase: phase)
                    )
                    ctx.fill(
                        arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                        with: .color(cyanColor)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func draftPreviewArcLayer(from: LayoutNode, to: LayoutNode, allNodes: [LayoutNode]) -> some View {
        Canvas { ctx, _ in
            let arc = computePeerArc(from: from, to: to, slotIndex: controller.links.count, allNodes: allNodes)
            ctx.stroke(
                arc.path,
                with: .color(accentColor),
                style: StrokeStyle(lineWidth: 2.1, lineCap: .round, dash: [6, 4])
            )
            ctx.fill(
                arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                with: .color(accentColor)
            )
        }
        .allowsHitTesting(false)
    }

    private func liveRubberBandLayer(from: LayoutNode, cursor: CGPoint, graph: ComputedGraph) -> some View {
        Canvas { ctx, _ in
            let snapNode: LayoutNode? = {
                guard let hid = hoverNodeId, hid != from.id, let n = graph.byId[hid], !n.isGhost else { return nil }
                return n
            }()
            let target = snapNode ?? LayoutNode(
                id: "__cursor__", label: "", subtitle: "", iconName: "", isLocal: false, isGhost: false,
                isMultiHop: false, isActivatedGhost: false, shortBadge: nil, ring: 0, parentId: nil,
                w: 0, h: 0, cx: cursor.x, cy: cursor.y
            )
            let arc = computeRadialArc(from: from, to: target, lift: 32, endPad: snapNode != nil ? 7 : 0)
            ctx.stroke(
                arc.path,
                with: .color(accentColor),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [5, 4])
            )
            ctx.fill(
                arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                with: .color(accentColor)
            )
        }
        .allowsHitTesting(false)
    }

    // MARK: - 3. Unified Architectural Node Cards (Anytime Aesthetic)

    @ViewBuilder
    private func solidNodeCard(node: SSHNode, layout: LayoutNode, graph: ComputedGraph) -> some View {
        let isHub = node.isLocal
        let isSource = activeLinkFrom == node.id
        let isDraftConsumer = pendingDraft?.consumerId == node.id
        let isDraftProvider = pendingDraft?.providerId == node.id
        let isHovered = hoverNodeId == node.id
        let isCandidate = activeLinkFrom != nil && activeLinkFrom != node.id
        let highlighted = isSource || isDraftConsumer || isDraftProvider || (isCandidate && isHovered)
        let probe = controller.probeStates[node.id] ?? .unknown

        let badgeText: String? = isSource
            ? "起点"
            : (isDraftConsumer ? "发起端" : (isDraftProvider ? "目标" : node.accessMode.shortBadge))
        let badgeColor: Color = isDraftProvider ? doneColor : (node.accessMode.isActivatedGhost && !isSource && !isDraftConsumer ? cyanColor : accentColor)

        let bgColor: Color = {
            if highlighted {
                return accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10)
            }
            if isHub {
                return accentColor.opacity(colorScheme == .dark ? 0.12 : 0.07)
            }
            return cardBgDefault
        }()

        let borderColor: Color = {
            if isSource || isDraftConsumer { return accentColor }
            if isDraftProvider { return doneColor }
            if isCandidate && isHovered { return accentColor.opacity(0.75) }
            if isHub { return accentColor.opacity(0.40) }
            if node.accessMode.isActivatedGhost { return cyanColor.opacity(0.38) }
            return isHovered ? Color.primary.opacity(0.24) : borderSubtle
        }()

        let dotColor: Color = {
            if isHub { return doneColor }
            switch probe {
            case .reachable: return doneColor
            case .unreachable: return Color.red.opacity(0.85)
            case .probing: return cyanColor
            case .unknown: return Color.secondary.opacity(0.45)
            }
        }()

        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 6) {
                Image(systemName: layout.iconName)
                    .font(.system(size: isHub ? 13 : 12, weight: .medium))
                    .foregroundStyle(highlighted || isHub ? accentColor : (node.accessMode.isActivatedGhost ? cyanColor : Color.secondary))
                    .frame(width: 15)

                Text(layout.label)
                    .font(.system(size: isHub ? 12.5 : 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let b = badgeText {
                    Text(b)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(badgeColor.opacity(0.15), in: Capsule())
                } else if case .probing = probe {
                    ProgressView().controlSize(.mini).scaleEffect(0.55)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5.5, height: 5.5)
                }
            }

            Text(nodeSubtitle(node: node, probe: probe))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 11)
        .frame(width: layout.w, height: layout.h)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                    .fill(cardBgDefault)
                RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                    .fill(bgColor)
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                .strokeBorder(borderColor, lineWidth: (isSource || isDraftConsumer || isDraftProvider) ? 1.5 : 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? (isHub ? 0.28 : 0.18) : (isHub ? 0.08 : 0.05)), radius: isHub ? 8 : 4, y: 2)
        .help(nodeTooltip(node: node, probe: probe))
        .contextMenu {
            if !node.isLocal {
                Button {
                    controller.openNodeTerminal(node: node)
                } label: {
                    Label("在终端打开 \(node.displayName)", systemImage: "terminal")
                }
                if node.accessMode.isActivatedGhost {
                    Divider()
                    Button(role: .destructive) {
                        withAnimation(.snappy(duration: 0.2)) {
                            controller.deactivateNode(id: node.id)
                        }
                    } label: {
                        Label("取消激活借道", systemImage: "minus.circle")
                    }
                }
            }
        }
        .onHover { over in
            if over { hoverNodeId = node.id }
            else if hoverNodeId == node.id { hoverNodeId = nil }
        }
        .onTapGesture {
            withAnimation(.snappy(duration: 0.18)) {
                handleNodeTap(node)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named("world"))
                .onChanged { value in
                    guard !node.isLocal else { return }
                    selectedSourceId = nil
                    selectedGhostId = nil
                    selectedLinkId = nil
                    pendingDraft = nil
                    draggingFromId = node.id
                    dragPoint = value.location
                    hoverNodeId = hitTestSolidNode(at: value.location, excluding: node.id, in: graph.nodes)
                }
                .onEnded { value in
                    guard !node.isLocal else { return }
                    let target = hitTestSolidNode(at: value.location, excluding: node.id, in: graph.nodes)
                    draggingFromId = nil
                    dragPoint = nil
                    hoverNodeId = nil
                    if let targetId = target {
                        withAnimation(.snappy(duration: 0.2)) {
                            openDraft(consumerId: node.id, providerId: targetId)
                        }
                    }
                }
        )
        .position(x: layout.cx, y: layout.cy)
    }

    // Outer dashed + softly blurred Ghost Relay Card (same refined Anytime card geometry!)
    @ViewBuilder
    private func ghostNodeCard(ghost: DiscoveredGhostHost, layout: LayoutNode, focalId: String?) -> some View {
        let isSelected = selectedGhostId == ghost.id
        let isHovered = hoverNodeId == ghost.id
        let isParentFocused = focalId == ghost.viaNodeId
        let state = controller.ghostStates[ghost.id] ?? .idle
        let isActivating: Bool = {
            if case .activating = state { return true }
            return false
        }()
        let isFailed: Bool = {
            if case .failed = state { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isActivating {
                    ProgressView().controlSize(.mini).scaleEffect(0.6)
                        .frame(width: 14)
                } else {
                    Image(systemName: "plus.circle.dashed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSelected ? cyanColor : (isFailed ? Color.orange : Color.secondary))
                        .frame(width: 14)
                }

                Text(ghost.alias)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(isSelected || isHovered ? 0.92 : 0.72))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(isActivating ? "探活" : "激活")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(isSelected || isHovered ? cyanColor : .secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background((isSelected || isHovered ? cyanColor : Color.primary).opacity(0.10), in: Capsule())
            }

            Text(ghost.subtitle.isEmpty ? "经 \(ghost.viaDisplayName)" : ghost.subtitle)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .frame(width: layout.w, height: layout.h)
        .background(cardBgDefault.opacity(colorScheme == .dark ? 0.68 : 0.78), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isActivating || isSelected ? cyanColor.opacity(0.85)
                        : (isFailed ? Color.orange.opacity(0.65)
                            : Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.22)),
                    style: StrokeStyle(lineWidth: isSelected || isActivating ? 1.4 : 1.0, dash: [5, 4])
                )
        )
        .opacity(isSelected || isActivating ? 0.98 : (isHovered || isParentFocused ? 0.88 : 0.54))
        .blur(radius: (isSelected || isActivating || isHovered) ? 0 : 0.5)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isSelected)
        .help("经由 \(ghost.viaDisplayName) 发现的外围可借道主机 \(ghost.alias) · 点击激活")
        .onHover { over in
            if over { hoverNodeId = ghost.id }
            else if hoverNodeId == ghost.id { hoverNodeId = nil }
        }
        .onTapGesture {
            withAnimation(.snappy(duration: 0.2)) {
                selectedSourceId = nil
                selectedLinkId = nil
                pendingDraft = nil
                selectedGhostId = (selectedGhostId == ghost.id) ? nil : ghost.id
            }
        }
        .position(x: layout.cx, y: layout.cy)
    }

    private func nodeSubtitle(node: SSHNode, probe: NodeProbeState) -> String {
        if node.isLocal { return "本机中枢" }
        let rttSuffix: String = {
            if case .reachable(let ms) = probe { return " · \(ms)ms" }
            if case .unreachable = probe { return " · 不可达" }
            return ""
        }()
        let base = node.subtitle.isEmpty ? "直连 SSH" : node.subtitle
        return base + rttSuffix
    }

    private func nodeTooltip(node: SSHNode, probe: NodeProbeState) -> String {
        if node.isLocal {
            return "本机（\(node.effectiveUser)@localhost）— 将任意远端节点拖向此处即可反向连回本机"
        }
        if case .unreachable(let reason) = probe {
            return "\(node.displayName) · 不可达：\(reason)"
        }
        return "\(node.displayName)（\(node.effectiveUser)@\(node.hostName ?? node.alias):\(node.port)）\n拖曳拉线建立免密反向 SSH · 右键可打开终端"
    }

    // MARK: - 4. Midpoint Pill, Legend & Notice Pill

    @ViewBuilder
    private func arcMidpointPill(link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        let isSelected = selectedLinkId == link.id
        let tone: Color = {
            if isSelected { return accentColor }
            switch link.state {
            case .active: return low ? .orange : doneColor
            case .connecting: return cyanColor
            case .failed: return .red
            case .stopping: return .gray
            }
        }()

        Button {
            withAnimation(.snappy(duration: 0.18)) {
                pendingDraft = nil
                selectedSourceId = nil
                selectedGhostId = nil
                selectedLinkId = (selectedLinkId == link.id) ? nil : link.id
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(tone).frame(width: 5.5, height: 5.5)
                if let port = link.remotePort, link.state == .active {
                    Text(":\(port)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                    Text(link.formattedRemaining(at: nowMono))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tone)
                } else if case .connecting = link.state {
                    Text("建立中…").font(.system(size: 10, weight: .medium))
                } else if case .failed = link.state {
                    Text("失败").font(.system(size: 10, weight: .semibold)).foregroundStyle(.red)
                } else {
                    Text("断开中").font(.system(size: 10))
                }
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(cardBgDefault, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tone.opacity(isSelected ? 0.85 : 0.42), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .onHover { over in
            if over { hoverLinkId = link.id }
            else if hoverLinkId == link.id { hoverLinkId = nil }
        }
    }

    private var legendStrip: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Rectangle()
                    .fill(Color.primary.opacity(0.28))
                    .frame(width: 16, height: 1.5)
                Text("固有 SSH 链路")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 5) {
                HStack(spacing: 2) {
                    Rectangle().fill(doneColor).frame(width: 4, height: 1.5)
                    Rectangle().fill(doneColor).frame(width: 4, height: 1.5)
                    Rectangle().fill(doneColor).frame(width: 4, height: 1.5)
                }
                Text("免密反向 SSH")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if !controller.ghostHosts.isEmpty {
                HStack(spacing: 5) {
                    HStack(spacing: 2) {
                        Rectangle().fill(cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                        Rectangle().fill(cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                        Rectangle().fill(cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                    }
                    Text("外围可激活借道机")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func noticePill(_ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(doneColor).frame(width: 5.5, height: 5.5)
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Button {
                controller.clearNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(cardBgDefault, in: Capsule())
        .overlay(Capsule().strokeBorder(doneColor.opacity(0.35), lineWidth: 1))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 6, y: 2)
    }

    // MARK: - 5. Docked Architectural Bottom Sheets (Anytime Precision Layout)

    @ViewBuilder
    private func bottomDockedSheet(nowMono: ContinuousClock.Instant) -> some View {
        if let gid = selectedGhostId,
           let ghost = controller.ghostHosts.first(where: { $0.id == gid }) {
            ghostSheet(ghost: ghost)
        } else if let draft = pendingDraft,
                  let consumer = controller.topology.node(id: draft.consumerId),
                  let provider = controller.topology.node(id: draft.providerId) {
            draftSheet(draft: draft, consumer: consumer, provider: provider)
        } else if let sid = selectedLinkId,
                  let link = controller.links.first(where: { $0.id == sid }) {
            inspectorSheet(link: link, nowMono: nowMono)
        }
    }

    private func ghostSheet(ghost: DiscoveredGhostHost) -> some View {
        let state = controller.ghostStates[ghost.id] ?? .idle
        let isActivating: Bool = {
            if case .activating = state { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle().strokeBorder(cyanColor, lineWidth: 1.5).frame(width: 7, height: 7)
                Text("激活外围借道机 · \(ghost.alias)")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("经由 \(ghost.viaDisplayName)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(cyanColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1.5)
                    .background(cyanColor.opacity(0.12), in: Capsule())
                if !ghost.subtitle.isEmpty {
                    Text(ghost.subtitle)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("默认仅内存生效 · 0 改动远端")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                closeSheetButton { selectedGhostId = nil }
            }

            HStack(spacing: 10) {
                Toggle(isOn: $persistActivatedToConfig) {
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
                        if isActivating { ProgressView().controlSize(.mini).scaleEffect(0.72) }
                        Text(isActivating ? "探活激活中…" : "激活借道")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5.5)
                    .background(accentColor, in: RoundedRectangle(cornerRadius: 7))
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

    private func draftSheet(draft: PendingDraft, consumer: SSHNode, provider: SSHNode) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("让 \(consumer.displayName) 反向 SSH 连入 \(provider.displayName)")
                    .font(.system(size: 12.5, weight: .semibold))

                if !provider.isLocal {
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            pendingDraft = PendingDraft(consumerId: provider.id, providerId: consumer.id, ttl: draft.ttl)
                        }
                    } label: {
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

                Spacer()

                Text("自动映射单密钥免密通道 · 断开即销毁 · 0 残留")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                closeSheetButton { pendingDraft = nil }
            }

            HStack(spacing: 8) {
                Text("保持")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                ForEach(RelayTTL.allCases) { ttl in
                    let on = draft.ttl == ttl
                    Button {
                        pendingDraft?.ttl = ttl
                    } label: {
                        Text(ttl.label)
                            .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? accentColor : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(on ? accentColor.opacity(0.15) : Color.primary.opacity(0.05), in: Capsule())
                            .overlay(Capsule().strokeBorder(on ? accentColor.opacity(0.45) : Color.clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        let createdId = controller.createRelay(consumerId: consumer.id, providerId: provider.id, ttl: draft.ttl)
                        pendingDraft = nil
                        selectedLinkId = createdId
                    }
                } label: {
                    Text("建立反向 SSH")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(accentColor, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func inspectorSheet(link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        let tone: Color = link.state == .active ? (low ? .orange : doneColor) : (link.state.isLive ? cyanColor : .red)

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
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
                        .foregroundStyle(mode.isActive ? doneColor : .orange)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background((mode.isActive ? doneColor : Color.orange).opacity(0.12), in: Capsule())
                }

                if link.state == .active {
                    Text("剩余 \(link.formattedRemaining(at: nowMono))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.055), in: Capsule())
                }

                Spacer()

                if link.state == .active {
                    Text("已自动复制 · 去 \(link.consumerName) 终端粘贴回车即连 \(link.providerName)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                closeSheetButton { selectedLinkId = nil }
            }

            if case .failed(let reason) = link.state {
                HStack(spacing: 10) {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                    Spacer()
                    Button("重试 (\(link.requestedTTL.label))") {
                        selectedLinkId = controller.createRelay(consumerId: link.consumerId, providerId: link.providerId, ttl: link.requestedTTL)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("清除") {
                        controller.dismissFailed(linkId: link.id)
                        selectedLinkId = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if let cmd = link.sshCommand, let scpCmd = link.scpCommand {
                HStack(spacing: 8) {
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
                        Label("在终端打开 \(link.consumerName)", systemImage: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(doneColor)
                    .controlSize(.small)

                    Button(copiedTag == "ssh-\(link.id)" ? "已复制 ✓" : "复制 SSH") {
                        copy(cmd, tag: "ssh-\(link.id)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(copiedTag == "scp-\(link.id)" ? "已复制 ✓" : "SCP") {
                        copy(scpCmd, tag: "scp-\(link.id)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("+30m") {
                        controller.extend(linkId: link.id, by: 1800)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("断开", role: .destructive) {
                        withAnimation(.snappy(duration: 0.18)) {
                            controller.disconnect(linkId: link.id)
                            selectedLinkId = nil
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
                        selectedLinkId = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func closeSheetButton(action: @escaping () -> Void) -> some View {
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

    // MARK: - 6. Anytime Star-of-Stars Layout + 6-Pass Repulsion + Auto-Framing

    private func buildStarOfStarsGraph(in size: CGSize) -> ComputedGraph {
        let solidNodes = controller.topology.nodes
        let ghosts = controller.ghostHosts
        let localID = SSHNode.localNodeID

        var parentBySolid: [String: String] = [:]
        var childrenBySolid: [String: [SSHNode]] = [:]
        for e in controller.topology.staticEdges {
            if parentBySolid[e.to] == nil {
                parentBySolid[e.to] = e.from
            }
        }

        // Split direct (Ring 1) vs bridged downstream (Ring 2+)
        var direct: [SSHNode] = []
        var bridged: [SSHNode] = []
        for n in solidNodes where !n.isLocal {
            let p = parentBySolid[n.id]
            if let p, p != localID, solidNodes.contains(where: { $0.id == p }) {
                bridged.append(n)
                childrenBySolid[p, default: []].append(n)
            } else {
                direct.append(n)
                parentBySolid[n.id] = localID
            }
        }

        var ghostsByParent: [String: [DiscoveredGhostHost]] = [:]
        for g in ghosts {
            ghostsByParent[g.viaNodeId, default: []].append(g)
        }

        // Total child count (solid bridged + outer ghost hosts) determines sector weight & angle-0 placement!
        func childCount(of nodeId: String) -> Int {
            (childrenBySolid[nodeId]?.count ?? 0) + (ghostsByParent[nodeId]?.count ?? 0)
        }

        // Busiest jump host sits cleanly at angle 0 (Right) so its fan opens into spacious right-hand canvas
        direct.sort { a, b in
            let ca = childCount(of: a.id)
            let cb = childCount(of: b.id)
            if ca != cb { return ca > cb }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }

        var layoutNodes: [LayoutNode] = []
        var orbitRings: [OrbitRing] = []

        if let local = solidNodes.first(where: { $0.isLocal }) {
            layoutNodes.append(LayoutNode(
                id: local.id, label: local.displayName, subtitle: "本机中枢", iconName: "laptopcomputer",
                isLocal: true, isGhost: false, isMultiHop: false, isActivatedGhost: false, shortBadge: nil,
                ring: 0, parentId: nil, w: hubW, h: hubH, cx: 0, cy: 0
            ))
        }

        let hasOuter = !bridged.isEmpty || !ghosts.isEmpty
        let directCount = direct.count
        let r1x: CGFloat = directCount == 1 ? 215 : (hasOuter ? 215 : 245)
        let r1y: CGFloat = directCount == 1 ? 0 : (hasOuter ? 148 : 168)

        if directCount >= 2 {
            orbitRings.append(OrbitRing(id: "ring-center", cx: 0, cy: 0, rx: r1x, ry: r1y, primary: true))
        }

        let weights: [CGFloat] = direct.map { n in
            let c = childCount(of: n.id)
            return c > 0 ? max(1.8, CGFloat(c) * 0.92) : 1.0
        }
        let totalWeight = max(1.0, weights.reduce(0, +))
        let firstSpan = (2 * .pi) * ((weights.first ?? 1.0) / totalWeight)
        var angleCursor: CGFloat = directCount == 1 ? 0 : -firstSpan / 2

        var directMeta: [String: (cx: CGFloat, cy: CGFloat, theta: CGFloat, span: CGFloat)] = [:]

        for (idx, n) in direct.enumerated() {
            let span = directCount == 1 ? (2 * .pi) : (2 * .pi) * (weights[idx] / totalWeight)
            let theta = directCount == 1 ? 0 : (angleCursor + span / 2)
            angleCursor += span

            let cx = directCount == 1 ? r1x : cos(theta) * r1x
            let cy = directCount == 1 ? 0 : sin(theta) * r1y
            layoutNodes.append(LayoutNode(
                id: n.id, label: n.displayName, subtitle: n.subtitle,
                iconName: "server.rack",
                isLocal: false, isGhost: false, isMultiHop: false, isActivatedGhost: n.accessMode.isActivatedGhost,
                shortBadge: n.accessMode.shortBadge, ring: 1, parentId: localID,
                w: nodeW, h: nodeH, cx: cx, cy: cy
            ))
            directMeta[n.id] = (cx, cy, theta, span)
        }

        // Fan both solid bridged children AND outer ghost hosts smoothly around each parent jump hub (Star-of-Stars!)
        for parent in direct {
            let solidKids = childrenBySolid[parent.id] ?? []
            let ghostKids = ghostsByParent[parent.id] ?? []
            let totalKids = solidKids.count + ghostKids.count
            guard totalKids > 0, let meta = directMeta[parent.id] else { continue }

            let childRx: CGFloat = totalKids >= 5 ? 255 : 220
            let childRy: CGFloat = totalKids >= 5 ? 215 : 175
            let maxFan: CGFloat = directCount == 1
                ? min(.pi * 1.18, max(0.55, CGFloat(totalKids - 1) * 0.40))
                : min(.pi * 0.96, max(0.45, min(meta.span * 0.92, CGFloat(totalKids - 1) * 0.40)))

            if totalKids >= 2 {
                orbitRings.append(OrbitRing(id: "ring-\(parent.id)", cx: meta.cx, cy: meta.cy, rx: childRx, ry: childRy, primary: false))
            }

            var slotIdx = 0
            for kid in solidKids {
                let offset: CGFloat = totalKids == 1 ? 0 : (-maxFan / 2 + maxFan * CGFloat(slotIdx) / CGFloat(max(1, totalKids - 1)))
                let theta = meta.theta + offset
                slotIdx += 1
                layoutNodes.append(LayoutNode(
                    id: kid.id, label: kid.displayName, subtitle: kid.subtitle,
                    iconName: "point.topleft.down.to.point.bottomright.curvepath",
                    isLocal: false, isGhost: false, isMultiHop: true, isActivatedGhost: kid.accessMode.isActivatedGhost,
                    shortBadge: kid.accessMode.shortBadge, ring: 2, parentId: parent.id,
                    w: nodeW, h: nodeH,
                    cx: meta.cx + cos(theta) * childRx,
                    cy: meta.cy + sin(theta) * childRy
                ))
            }

            for ghost in ghostKids {
                let offset: CGFloat = totalKids == 1 ? 0 : (-maxFan / 2 + maxFan * CGFloat(slotIdx) / CGFloat(max(1, totalKids - 1)))
                let theta = meta.theta + offset
                slotIdx += 1
                layoutNodes.append(LayoutNode(
                    id: ghost.id, label: ghost.alias, subtitle: ghost.subtitle,
                    iconName: "plus.circle.dashed",
                    isLocal: false, isGhost: true, isMultiHop: true, isActivatedGhost: false,
                    shortBadge: nil, ring: 2, parentId: parent.id,
                    w: ghostW, h: ghostH,
                    cx: meta.cx + cos(theta) * childRx,
                    cy: meta.cy + sin(theta) * childRy
                ))
            }
        }

        // Also handle any ghosts whose parent is itself a Ring-2 solid node
        let placedIds = Set(layoutNodes.map(\.id))
        let unplacedGhosts = ghosts.filter { !placedIds.contains($0.id) }
        if !unplacedGhosts.isEmpty {
            let curById = Dictionary(uniqueKeysWithValues: layoutNodes.map { ($0.id, $0) })
            for (idx, ghost) in unplacedGhosts.enumerated() {
                let p = curById[ghost.viaNodeId]
                let baseAngle = p != nil ? atan2(p!.cy, p!.cx) : .pi
                let theta = baseAngle + CGFloat(idx - unplacedGhosts.count / 2) * 0.35
                let baseX = p?.cx ?? 0
                let baseY = p?.cy ?? 0
                layoutNodes.append(LayoutNode(
                    id: ghost.id, label: ghost.alias, subtitle: ghost.subtitle,
                    iconName: "plus.circle.dashed",
                    isLocal: false, isGhost: true, isMultiHop: true, isActivatedGhost: false,
                    shortBadge: nil, ring: 3, parentId: ghost.viaNodeId,
                    w: ghostW, h: ghostH,
                    cx: baseX + cos(theta) * 210,
                    cy: baseY + sin(theta) * 165
                ))
            }
        }

        // 8-pass gentle pairwise repulsion so cards NEVER overlap regardless of ghost/host count!
        for _ in 0..<8 {
            for i in 0..<layoutNodes.count {
                for j in (i + 1)..<layoutNodes.count {
                    let dx = layoutNodes[j].cx - layoutNodes[i].cx
                    let dy = layoutNodes[j].cy - layoutNodes[i].cy
                    let reqX = (layoutNodes[i].w + layoutNodes[j].w) / 2 + 22
                    let reqY = (layoutNodes[i].h + layoutNodes[j].h) / 2 + 16
                    let ox = reqX - abs(dx)
                    let oy = reqY - abs(dy)
                    if ox > 0 && oy > 0 {
                        let aFixed = layoutNodes[i].isLocal
                        let bFixed = layoutNodes[j].isLocal
                        if ox < oy {
                            let push = ox * 0.55 * (dx >= 0 ? 1 : -1)
                            if !aFixed && !bFixed { layoutNodes[i].cx -= push; layoutNodes[j].cx += push }
                            else if aFixed { layoutNodes[j].cx += push * 2 }
                            else if bFixed { layoutNodes[i].cx -= push * 2 }
                        } else {
                            let push = oy * 0.55 * (dy >= 0 ? 1 : -1)
                            if !aFixed && !bFixed { layoutNodes[i].cy -= push; layoutNodes[j].cy += push }
                            else if aFixed { layoutNodes[j].cy += push * 2 }
                            else if bFixed { layoutNodes[i].cy -= push * 2 }
                        }
                    }
                }
            }
        }

        // Smart 72% bounding-box auto-framing (matches Anytime exactly!)
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        for n in layoutNodes {
            minX = min(minX, n.cx - n.w / 2)
            maxX = max(maxX, n.cx + n.w / 2)
            minY = min(minY, n.cy - n.h / 2)
            maxY = max(maxY, n.cy + n.h / 2)
        }
        let boxMidX = minX.isFinite ? (minX + maxX) / 2 : 0
        let boxMidY = minY.isFinite ? (minY + maxY) / 2 : 0
        let shiftX = size.width / 2 - boxMidX * 0.72
        let shiftY = size.height / 2 - boxMidY * 0.72

        for i in 0..<layoutNodes.count {
            layoutNodes[i].cx += shiftX
            layoutNodes[i].cy += shiftY
        }
        for i in 0..<orbitRings.count {
            orbitRings[i].cx += shiftX
            orbitRings[i].cy += shiftY
        }

        let byId = Dictionary(uniqueKeysWithValues: layoutNodes.map { ($0.id, $0) })
        var structuralEdges: [(from: LayoutNode, to: LayoutNode, isGhost: Bool)] = []
        for n in layoutNodes {
            if let pid = n.parentId, let p = byId[pid] {
                structuralEdges.append((from: p, to: n, isGhost: n.isGhost))
            }
        }

        return ComputedGraph(nodes: layoutNodes, byId: byId, orbitRings: orbitRings, structuralEdges: structuralEdges)
    }

    // MARK: - 7. Anytime Obstacle-Aware Arc Routing & Interaction Helpers

    private func trimToNodeRim(_ node: LayoutNode, towardX: CGFloat, towardY: CGFloat, pad: CGFloat = 4) -> CGPoint {
        let dx = towardX - node.cx
        let dy = towardY - node.cy
        let len = hypot(dx, dy)
        guard len >= 1 else { return CGPoint(x: node.cx, y: node.cy) }
        let ux = dx / len
        let uy = dy / len
        let hw = node.w / 2 + pad
        let hh = node.h / 2 + pad
        let tx = abs(ux) > 0.0001 ? hw / abs(ux) : 1e9
        let ty = abs(uy) > 0.0001 ? hh / abs(uy) : 1e9
        let t = min(tx, ty)
        return CGPoint(x: node.cx + ux * t, y: node.cy + uy * t)
    }

    private func computeRadialArc(from: LayoutNode, to: LayoutNode, lift: CGFloat = 0, endPad: CGFloat = 6) -> CubicArc {
        let dx = to.cx - from.cx
        let dy = to.cy - from.cy
        let len = max(1, hypot(dx, dy))
        let mx = (from.cx + to.cx) / 2
        let my = (from.cy + to.cy) / 2
        let nx = -dy / len
        let ny = dx / len
        let qx = mx + nx * lift
        let qy = my + ny * lift

        let start = trimToNodeRim(from, towardX: qx, towardY: qy, pad: 3)
        let end = to.w > 0 ? trimToNodeRim(to, towardX: qx, towardY: qy, pad: endPad) : CGPoint(x: to.cx, y: to.cy)

        if abs(lift) < 0.5 {
            let c1x = start.x + (end.x - start.x) * 0.35
            let c1y = start.y + (end.y - start.y) * 0.35
            let c2x = start.x + (end.x - start.x) * 0.65
            let c2y = start.y + (end.y - start.y) * 0.65
            return CubicArc(
                sx: start.x, sy: start.y, c1x: c1x, c1y: c1y, c2x: c2x, c2y: c2y, ex: end.x, ey: end.y,
                mid: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            )
        }

        let c1x = start.x + (2.0 / 3.0) * (qx - start.x)
        let c1y = start.y + (2.0 / 3.0) * (qy - start.y)
        let c2x = end.x + (2.0 / 3.0) * (qx - end.x)
        let c2y = end.y + (2.0 / 3.0) * (qy - end.y)
        let mid = CGPoint(
            x: 0.25 * start.x + 0.5 * qx + 0.25 * end.x,
            y: 0.25 * start.y + 0.5 * qy + 0.25 * end.y
        )
        return CubicArc(sx: start.x, sy: start.y, c1x: c1x, c1y: c1y, c2x: c2x, c2y: c2y, ex: end.x, ey: end.y, mid: mid)
    }

    private func scoreArcObstacles(_ arc: CubicArc, fromId: String, toId: String, allNodes: [LayoutNode]) -> Int {
        guard allNodes.count > 2 else { return 0 }
        var hits = 0
        let pad: CGFloat = 14
        let pillHalfW: CGFloat = 42
        let pillHalfH: CGFloat = 12
        for obs in allNodes where obs.id != fromId && obs.id != toId {
            let x0 = obs.x - pad
            let x1 = obs.x + obs.w + pad
            let y0 = obs.y - pad
            let y1 = obs.y + obs.h + pad
            if arc.mid.x + pillHalfW >= obs.x - 4 && arc.mid.x - pillHalfW <= obs.x + obs.w + 4
                && arc.mid.y + pillHalfH >= obs.y - 4 && arc.mid.y - pillHalfH <= obs.y + obs.h + 4 {
                hits += 4
            }
            for s in 1...7 {
                let t = 0.1 + CGFloat(s) * 0.1
                let u = 1 - t
                let px = u * u * u * arc.sx + 3 * u * u * t * arc.c1x + 3 * u * t * t * arc.c2x + t * t * t * arc.ex
                let py = u * u * u * arc.sy + 3 * u * u * t * arc.c1y + 3 * u * t * t * arc.c2y + t * t * t * arc.ey
                if px >= x0 && px <= x1 && py >= y0 && py <= y1 {
                    hits += 1
                }
            }
        }
        return hits
    }

    private func computePeerArc(from: LayoutNode, to: LayoutNode, slotIndex: Int, allNodes: [LayoutNode]) -> CubicArc {
        let dist = hypot(to.cx - from.cx, to.cy - from.cy)
        let baseLift = max(46, min(76, dist * 0.20)) + CGFloat(slotIndex) * 22
        let candidates = [baseLift, -baseLift, baseLift * 1.65, -baseLift * 1.65, baseLift * 2.35, -baseLift * 2.35]
        var bestArc = computeRadialArc(from: from, to: to, lift: baseLift, endPad: 7)
        var bestScore = Int.max
        for cand in candidates {
            let arc = computeRadialArc(from: from, to: to, lift: cand, endPad: 7)
            let score = scoreArcObstacles(arc, fromId: from.id, toId: to.id, allNodes: allNodes)
            if score == 0 { return arc }
            if score < bestScore {
                bestScore = score
                bestArc = arc
            }
        }
        return bestArc
    }

    private func arrowheadPath(ex: CGFloat, ey: CGFloat, c2x: CGFloat, c2y: CGFloat, size: CGFloat, halfW: CGFloat) -> Path {
        var dx = ex - c2x
        var dy = ey - c2y
        let len = hypot(dx, dy)
        if len < 0.001 { dx = 1; dy = 0 } else { dx /= len; dy /= len }
        let px = -dy
        let py = dx
        let bx = ex - dx * size
        let by = ey - dy * size
        var p = Path()
        p.move(to: CGPoint(x: ex, y: ey))
        p.addLine(to: CGPoint(x: bx + px * halfW, y: by + py * halfW))
        p.addLine(to: CGPoint(x: bx - px * halfW, y: by - py * halfW))
        p.closeSubpath()
        return p
    }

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

    private func hitTestSolidNode(at pt: CGPoint, excluding: String, in nodes: [LayoutNode]) -> String? {
        for n in nodes.reversed() where !n.isGhost && n.id != excluding {
            let rect = CGRect(x: n.x - 8, y: n.y - 8, width: n.w + 16, height: n.h + 16)
            if rect.contains(pt) {
                return n.id
            }
        }
        return nil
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
