import AppKit
import SwiftUI
import RetunnelCore

private struct PendingDraft: Equatable {
    var consumerId: String
    var providerId: String
    var ttl: RelayTTL = .min30
}

private extension CubicArc {
    var swiftUIPath: Path {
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

struct TopologyCanvasView: View {
    @ObservedObject var controller: RetunnelController
    @ObservedObject var updater: UpdateManager
    @ObservedObject private var l10n = LocalizationStore.shared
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

    private var theme: RetunnelTheme {
        RetunnelTheme(colorScheme: colorScheme)
    }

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
            // 1. Clean 46px unified architectural header bar (flush with traffic lights)
            headerBar

            Rectangle()
                .fill(theme.borderSubtle)
                .frame(height: 1)

            // 2. Main spatial canvas (resizes cleanly when bottom sheet opens — never covers nodes)
            GeometryReader { geo in
                let graph = TopologyGraph.buildStarOfStarsLayout(
                    topology: controller.topology,
                    ghosts: controller.ghostHosts,
                    in: geo.size
                )
                let focalId = activeLinkFrom ?? hoverNodeId ?? selectedGhostId

                ZStack {
                    // Calm solid backdrop + empty-canvas pan & double-click reset catcher
                    theme.canvasBg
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

                    // Native macOS two-finger trackpad pan + Command+Scroll zoom bridge
                    CanvasTrackpadOverlay(
                        onPanDelta: { delta in
                            panOffset = CGSize(
                                width: panOffset.width + delta.width,
                                height: panOffset.height + delta.height
                            )
                        },
                        onZoomFactor: { factor in
                            zoomScale = min(1.50, max(0.60, zoomScale * factor))
                        }
                    )

                    // Pannable & Zoomable World Space
                    ZStack {
                        // Layer 0: Subtle concentric orbital rings
                        orbitRingsLayer(graph.orbitRings)

                        // Layer 1: Structural SSH spokes + outer 1st-hop ghost spokes (full upstream+downstream illumination!)
                        structuralEdgesLayer(graph: graph, focalId: focalId)

                        // Layer 2: Active reverse SSH obstacle-aware Bezier arcs
                        reverseArcsLayer(graph: graph, nowMono: nowMono)

                        // Layer 2b: Lightweight animated dash only while a relay is handshaking
                        if hasConnecting && !reduceMotion {
                            connectingArcsLayer(graph: graph)
                        }

                        // Layer 2c: Draft preview arc before submitting
                        if let draft = pendingDraft,
                           let from = graph.byId[draft.consumerId],
                           let to = graph.byId[draft.providerId] {
                            draftPreviewArcLayer(from: from, to: to, allNodes: graph.nodes)
                        }

                        // Layer 3: Live elastic rubber-band drag wire
                        if let fromId = draggingFromId, let from = graph.byId[fromId], let cursor = dragPoint {
                            liveRubberBandLayer(from: from, cursor: cursor, graph: graph)
                        }

                        // Layer 4: Outer discovered 1st-hop ghost cards
                        ForEach(controller.ghostHosts) { ghost in
                            if let ln = graph.byId[ghost.id] {
                                ghostNodeCard(ghost: ghost, layout: ln, focalId: focalId)
                            }
                        }

                        // Layer 5: Solid architectural node cards (This Mac hub + SSH hosts)
                        ForEach(controller.topology.nodes) { node in
                            if let ln = graph.byId[node.id] {
                                solidNodeCard(node: node, layout: ln, graph: graph)
                            }
                        }

                        // Layer 6: Clean midpoint pills on active reverse arcs
                        ForEach(Array(controller.links.enumerated()), id: \.element.id) { idx, link in
                            if let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] {
                                let arc = TopologyGraph.computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                                arcMidpointPill(link: link, nowMono: nowMono)
                                    .position(arc.mid)
                            }
                        }
                    }
                    .coordinateSpace(name: "world")
                    .scaleEffect(effectiveScale, anchor: .center)
                    .offset(effectivePan)

                    // Bottom-left quiet Legend (hidden when bottom sheet is open)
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

                    // Bottom-right dismissible whisper toast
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

            // 3. Docked Bottom Sheet (Ghost / Draft / Active Relay / Selected Node Inspector)
            if hasBottomSheet {
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 1)

                bottomDockedSheet(nowMono: nowMono)
                    .background(theme.chromeBg)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(theme.chromeBg)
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
        if let srcId = selectedSourceId, controller.topology.node(id: srcId) != nil { return true }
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

    // MARK: - 1. Unified Architectural Header Bar

    private var headerBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(theme.accentColor)

            Text(L10n.tr("Retunnel 拓扑", "Retunnel Topology"))
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 5) {
                Circle()
                    .fill(!controller.activeLinks.isEmpty ? theme.doneColor : (!controller.ghostHosts.isEmpty ? theme.cyanColor : Color.secondary.opacity(0.5)))
                    .frame(width: 5.5, height: 5.5)
                Text(headerStatusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.055), in: Capsule())

            Spacer(minLength: 8)

            Text(headerHintText)
                .font(.system(size: 11))
                .foregroundStyle(activeLinkFrom != nil ? theme.accentColor : Color.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                if let rel = updater.state.availableRelease {
                    Button {
                        Task {
                            await updater.downloadAndInstall(release: rel) {
                                await controller.shutdownAllForQuit()
                            }
                        }
                    } label: {
                        Text(L10n.tr("升级 v\(rel.version)", "Update v\(rel.version)"))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(theme.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(theme.accentColor)
                    }
                    .buttonStyle(.plain)
                }

                headerGhostButton(
                    title: controller.isDiscovering ? L10n.tr("扫描中", "Scanning") : L10n.tr("发现外围", "Discover"),
                    icon: "antenna.radiowaves.left.and.right",
                    spinning: controller.isDiscovering,
                    disabled: controller.isDiscovering
                ) {
                    controller.discoverOuterHosts(silentIfEmpty: false)
                }

                headerGhostButton(
                    title: controller.isProbing ? L10n.tr("探测中", "Probing") : L10n.tr("测连通", "Probe"),
                    icon: "waveform.path.ecg",
                    spinning: controller.isProbing,
                    disabled: controller.isProbing
                ) {
                    controller.probeAllNodes()
                }

                headerGhostButton(title: L10n.tr("刷新", "Reload"), icon: "arrow.clockwise") {
                    controller.reloadConfig()
                    resetCamera()
                }

                if isPannedOrZoomed {
                    headerGhostButton(title: L10n.tr("归位", "Center"), icon: "scope") {
                        resetCamera()
                    }
                }

                Button {
                    l10n.toggleQuickLanguage()
                } label: {
                    Text(l10n.isEnglish ? "EN" : "中")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(theme.borderSubtle, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("Switch to English / 切换英文", "切换简体中文 / Switch to Chinese"))

                if !controller.activeLinks.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            controller.killAll()
                            selectedLinkId = nil
                        }
                    } label: {
                        Text(L10n.tr("全部断开", "Stop All"))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.leading, 78)
        .padding(.trailing, 14)
        .frame(height: 46)
        .background(theme.chromeBg)
    }

    private var headerStatusText: String {
        let hostCount = max(0, controller.topology.nodes.count - 1)
        var parts = [L10n.tr("\(hostCount) 台主机", hostCount == 1 ? "1 host" : "\(hostCount) hosts")]
        if !controller.activeLinks.isEmpty {
            let c = controller.activeLinks.count
            parts.append(L10n.tr("\(c) 条反向 SSH", c == 1 ? "1 relay" : "\(c) relays"))
        }
        if !controller.ghostHosts.isEmpty {
            parts.append(L10n.tr("+\(controller.ghostHosts.count) 可激活", "+\(controller.ghostHosts.count) 1-hop"))
        }
        return parts.joined(separator: " · ")
    }

    private var headerHintText: String {
        if let srcId = activeLinkFrom, let src = controller.topology.node(id: srcId) {
            return L10n.tr("正在从 \(src.displayName) 连线 · 拖向或点击目标节点（Esc 取消）", "Linking from \(src.displayName) · Drag or click target (Esc to cancel)")
        }
        if let gid = hoverNodeId, let ghost = controller.ghostHosts.first(where: { $0.id == gid }) {
            return L10n.tr("外围 1 跳直连机 \(ghost.alias)（经 \(ghost.viaDisplayName)）· 点击即可激活", "1-hop outer host \(ghost.alias) via \(ghost.viaDisplayName) · Click to activate")
        }
        if let hid = hoverNodeId, let node = controller.topology.node(id: hid) {
            let childrenCount = controller.topology.staticEdges.filter { $0.from == hid }.count
                + controller.ghostHosts.filter { $0.viaNodeId == hid }.count
            if childrenCount > 0 {
                return L10n.tr("\(node.displayName) 下游 \(childrenCount) 台 · 拖曳拉线建立免密反向 SSH", "\(node.displayName) (\(childrenCount) downstream) · Drag to another node for reverse SSH")
            }
            return L10n.tr("\(node.displayName) · 拖曳拉线到目标节点建立免密反向 SSH", "\(node.displayName) · Drag to any node to open reverse SSH")
        }
        return L10n.tr("拖节点连线建立免密反向 SSH · 双指滑动平移画布", "Drag between nodes for passwordless reverse SSH · Two-finger scroll to pan")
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
                    .lineLimit(1)
            }
            .foregroundStyle(disabled ? .tertiary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(theme.borderSubtle, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
    }

    // MARK: - 2. Canvas Layers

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

    private func structuralEdgesLayer(graph: ComputedTopologyGraph, focalId: String?) -> some View {
        let illuminated = focalId.map { TopologyGraph.illuminatedEdgeIds(in: graph, focalId: $0) } ?? []
        return Canvas { ctx, _ in
            let structNormal = Color.primary.opacity(colorScheme == .dark ? 0.19 : 0.22)
            let structMuted = Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.07)
            let ghostNormal = Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.16)

            for edge in graph.structuralEdges {
                let arc = TopologyGraph.computeRadialArc(from: edge.from, to: edge.to, lift: 0, endPad: edge.isGhost ? 5 : 6)
                let isLit = illuminated.contains(edge.id) || (edge.isGhost && selectedGhostId == edge.to.id)

                let col: Color
                if edge.isGhost {
                    col = isLit ? theme.cyanColor.opacity(0.78) : (focalId != nil ? structMuted : ghostNormal)
                } else {
                    col = isLit ? theme.accentColor : (focalId != nil ? structMuted : structNormal)
                }

                let style: StrokeStyle = edge.isGhost
                    ? StrokeStyle(lineWidth: isLit ? 1.5 : 1.1, lineCap: .round, dash: [4, 5])
                    : StrokeStyle(lineWidth: isLit ? 1.85 : 1.3, lineCap: .round)

                ctx.stroke(arc.swiftUIPath, with: .color(col), style: style)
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

    private func reverseArcsLayer(graph: ComputedTopologyGraph, nowMono: ContinuousClock.Instant) -> some View {
        Canvas { ctx, _ in
            for (idx, link) in controller.links.enumerated() {
                if case .connecting = link.state, !reduceMotion { continue }
                guard let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] else { continue }
                let arc = TopologyGraph.computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                let isSelected = selectedLinkId == link.id
                let isHovered = hoverLinkId == link.id
                let low = link.isLowTTL(at: nowMono)

                let tone: Color = {
                    if isSelected { return theme.accentColor }
                    switch link.state {
                    case .active: return low ? .orange : theme.doneColor
                    case .connecting: return theme.cyanColor
                    case .failed: return .red
                    case .stopping: return .gray
                    }
                }()

                ctx.stroke(
                    arc.swiftUIPath,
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

    private func connectingArcsLayer(graph: ComputedTopologyGraph) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10.0) * 30.0)
            Canvas { ctx, _ in
                for (idx, link) in controller.links.enumerated() {
                    guard case .connecting = link.state else { continue }
                    guard let from = graph.byId[link.consumerId], let to = graph.byId[link.providerId] else { continue }
                    let arc = TopologyGraph.computePeerArc(from: from, to: to, slotIndex: idx, allNodes: graph.nodes)
                    ctx.stroke(
                        arc.swiftUIPath,
                        with: .color(theme.cyanColor),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [6, 4], dashPhase: phase)
                    )
                    ctx.fill(
                        arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                        with: .color(theme.cyanColor)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func draftPreviewArcLayer(from: LayoutNode, to: LayoutNode, allNodes: [LayoutNode]) -> some View {
        Canvas { ctx, _ in
            let arc = TopologyGraph.computePeerArc(from: from, to: to, slotIndex: controller.links.count, allNodes: allNodes)
            ctx.stroke(
                arc.swiftUIPath,
                with: .color(theme.accentColor),
                style: StrokeStyle(lineWidth: 2.1, lineCap: .round, dash: [6, 4])
            )
            ctx.fill(
                arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                with: .color(theme.accentColor)
            )
        }
        .allowsHitTesting(false)
    }

    private func liveRubberBandLayer(from: LayoutNode, cursor: CGPoint, graph: ComputedTopologyGraph) -> some View {
        Canvas { ctx, _ in
            let snapNode: LayoutNode? = {
                guard let hid = hoverNodeId, hid != from.id, let n = graph.byId[hid], !n.isGhost else { return nil }
                return n
            }()
            let target = snapNode ?? LayoutNode.cursor(at: cursor)
            let arc = TopologyGraph.computeRadialArc(from: from, to: target, lift: 32, endPad: snapNode != nil ? 7 : 0)
            ctx.stroke(
                arc.swiftUIPath,
                with: .color(theme.accentColor),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [5, 4])
            )
            ctx.fill(
                arrowheadPath(ex: arc.ex, ey: arc.ey, c2x: arc.c2x, c2y: arc.c2y, size: 8, halfW: 4.2),
                with: .color(theme.accentColor)
            )
        }
        .allowsHitTesting(false)
    }

    // MARK: - 3. Unified Architectural Node Cards

    @ViewBuilder
    private func solidNodeCard(node: SSHNode, layout: LayoutNode, graph: ComputedTopologyGraph) -> some View {
        let isHub = node.isLocal
        let isSource = activeLinkFrom == node.id
        let isDraftConsumer = pendingDraft?.consumerId == node.id
        let isDraftProvider = pendingDraft?.providerId == node.id
        let isHovered = hoverNodeId == node.id
        let isCandidate = activeLinkFrom != nil && activeLinkFrom != node.id
        let highlighted = isSource || isDraftConsumer || isDraftProvider || (isCandidate && isHovered)
        let probe = controller.probeStates[node.id] ?? .unknown
        let identity = controller.nodeIdentities[node.id]

        let badgeText: String? = isSource
            ? L10n.tr("起点", "Source")
            : (isDraftConsumer ? L10n.tr("发起端", "From") : (isDraftProvider ? L10n.tr("目标", "Target") : node.accessMode.shortBadge))
        let badgeColor: Color = isDraftProvider ? theme.doneColor : (node.accessMode.isActivatedGhost && !isSource && !isDraftConsumer ? theme.cyanColor : theme.accentColor)

        let bgColor: Color = {
            if highlighted { return theme.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10) }
            if isHub { return theme.accentColor.opacity(colorScheme == .dark ? 0.12 : 0.07) }
            return theme.cardBg
        }()

        let borderColor: Color = {
            if isSource || isDraftConsumer { return theme.accentColor }
            if isDraftProvider { return theme.doneColor }
            if isCandidate && isHovered { return theme.accentColor.opacity(0.75) }
            if isHub { return theme.accentColor.opacity(0.40) }
            if node.accessMode.isActivatedGhost { return theme.cyanColor.opacity(0.38) }
            return isHovered ? Color.primary.opacity(0.24) : theme.borderSubtle
        }()

        let dotColor: Color = {
            if isHub { return theme.doneColor }
            switch probe {
            case .reachable: return theme.doneColor
            case .unreachable: return Color.red.opacity(0.85)
            case .probing: return theme.cyanColor
            case .unknown: return Color.secondary.opacity(0.45)
            }
        }()

        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 6) {
                Image(systemName: layout.iconName)
                    .font(.system(size: isHub ? 13 : 12, weight: .medium))
                    .foregroundStyle(highlighted || isHub ? theme.accentColor : (node.accessMode.isActivatedGhost ? theme.cyanColor : Color.secondary))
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

            HStack(spacing: 4) {
                Text(nodeSubtitle(node: node, probe: probe))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !isHub, identity?.primaryFingerprint != nil {
                    Spacer(minLength: 2)
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(theme.doneColor.opacity(0.75))
                }
            }
        }
        .padding(.horizontal, 11)
        .frame(width: layout.w, height: layout.h)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                    .fill(theme.cardBg)
                RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                    .fill(bgColor)
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: isHub ? 13 : 11, style: .continuous)
                .strokeBorder(borderColor, lineWidth: (isSource || isDraftConsumer || isDraftProvider) ? 1.5 : 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? (isHub ? 0.28 : 0.18) : (isHub ? 0.08 : 0.05)), radius: isHub ? 8 : 4, y: 2)
        .help(nodeTooltip(node: node, probe: probe, identity: identity))
        .contextMenu {
            if !node.isLocal {
                Button {
                    controller.openNodeTerminal(node: node)
                } label: {
                    Label(L10n.tr("在终端打开 \(node.displayName)", "Open \(node.displayName) in Terminal"), systemImage: "terminal")
                }

                Button {
                    controller.probeNode(id: node.id)
                } label: {
                    Label(L10n.tr("重新探测连通与指纹", "Probe Reachability & Host Key"), systemImage: "waveform.path.ecg")
                }

                if case .activatedJumpCredential = node.accessMode {
                    // Leaf node
                } else {
                    Button {
                        controller.discoverOuterHosts(forNodeId: node.id, silentIfEmpty: false)
                    } label: {
                        Label(L10n.tr("仅扫描 \(node.displayName) 下游主机", "Scan \(node.displayName) 1-Hop Hosts"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(controller.isDiscovering)
                }

                if node.accessMode.isActivatedGhost {
                    Divider()
                    Button(role: .destructive) {
                        withAnimation(.snappy(duration: 0.2)) {
                            controller.deactivateNode(id: node.id)
                            if selectedSourceId == node.id { selectedSourceId = nil }
                        }
                    } label: {
                        Label(L10n.tr("取消激活借道", "Deactivate Relay"), systemImage: "minus.circle")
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
                        .foregroundStyle(isSelected ? theme.cyanColor : (isFailed ? Color.orange : Color.secondary))
                        .frame(width: 14)
                }

                Text(ghost.alias)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(isSelected || isHovered ? 0.92 : 0.72))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(isActivating ? L10n.tr("探活", "Probing") : L10n.tr("激活", "Activate"))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(isSelected || isHovered ? theme.cyanColor : .secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background((isSelected || isHovered ? theme.cyanColor : Color.primary).opacity(0.10), in: Capsule())
            }

            Text(ghost.subtitle.isEmpty ? L10n.tr("经 \(ghost.viaDisplayName)", "via \(ghost.viaDisplayName)") : ghost.subtitle)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .frame(width: layout.w, height: layout.h)
        .background(theme.cardBg.opacity(colorScheme == .dark ? 0.68 : 0.78), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isActivating || isSelected ? theme.cyanColor.opacity(0.85)
                        : (isFailed ? Color.orange.opacity(0.65)
                            : Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.22)),
                    style: StrokeStyle(lineWidth: isSelected || isActivating ? 1.4 : 1.0, dash: [5, 4])
                )
        )
        .opacity(isSelected || isActivating ? 0.98 : (isHovered || isParentFocused ? 0.88 : 0.56))
        .blur(radius: (isSelected || isActivating || isHovered) ? 0 : 0.45)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isSelected)
        .help(L10n.tr("经由 \(ghost.viaDisplayName) 发现的 1 跳直连下游主机 \(ghost.alias) · 点击激活", "1-hop direct host \(ghost.alias) discovered via \(ghost.viaDisplayName) · Click to activate"))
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
        if node.isLocal { return L10n.tr("本机中枢", "Local Hub") }
        let rttSuffix: String = {
            if case .reachable(let ms) = probe { return " · \(ms)ms" }
            if case .unreachable = probe { return L10n.tr(" · 不可达", " · Unreachable") }
            return ""
        }()
        let base = node.subtitle.isEmpty ? L10n.tr("直连 SSH", "Direct SSH") : node.subtitle
        return base + rttSuffix
    }

    private func nodeTooltip(node: SSHNode, probe: NodeProbeState, identity: HostIdentity?) -> String {
        if node.isLocal {
            let fp = identity?.shortFingerprint.map { L10n.tr("\n主机指纹：\($0)", "\nHost Key: \($0)") } ?? ""
            return L10n.tr("本机（\(node.effectiveUser)@localhost）— 将任意远端节点拖向此处即可反向连回本机\(fp)", "This Mac (\(node.effectiveUser)@localhost) — drag any remote node here for reverse SSH back to Mac\(fp)")
        }
        if case .unreachable(let reason) = probe {
            return L10n.tr("\(node.displayName) · 不可达：\(reason)", "\(node.displayName) · Unreachable: \(reason)")
        }
        let fp = identity?.shortFingerprint.map { L10n.tr("\nSSHD 指纹：\($0)", "\nHost Key: \($0)") } ?? ""
        return L10n.tr("\(node.displayName)（\(node.effectiveUser)@\(node.hostName ?? node.alias):\(node.port)）\(fp)\n拖曳拉线建立免密反向 SSH · 右键更多操作", "\(node.displayName) (\(node.effectiveUser)@\(node.hostName ?? node.alias):\(node.port))\(fp)\nDrag to connect via passwordless reverse SSH · Right-click for actions")
    }

    // MARK: - 4. Midpoint Pill, Legend & Notice Pill

    @ViewBuilder
    private func arcMidpointPill(link: RelayLink, nowMono: ContinuousClock.Instant) -> some View {
        let low = link.isLowTTL(at: nowMono)
        let isSelected = selectedLinkId == link.id
        let tone: Color = {
            if isSelected { return theme.accentColor }
            switch link.state {
            case .active: return low ? .orange : theme.doneColor
            case .connecting: return theme.cyanColor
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
                    Text(":\(String(port))")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                    Text(link.formattedRemaining(at: nowMono))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tone)
                } else if case .connecting = link.state {
                    Text(L10n.tr("建立中…", "Connecting…")).font(.system(size: 10, weight: .medium))
                } else if case .failed = link.state {
                    Text(L10n.tr("失败", "Failed")).font(.system(size: 10, weight: .semibold)).foregroundStyle(.red)
                } else {
                    Text(L10n.tr("断开中", "Stopping")).font(.system(size: 10))
                }
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(theme.cardBg, in: Capsule())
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
                Text(L10n.tr("固有 SSH 链路", "Direct / Jump SSH"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 5) {
                HStack(spacing: 2) {
                    Rectangle().fill(theme.doneColor).frame(width: 4, height: 1.5)
                    Rectangle().fill(theme.doneColor).frame(width: 4, height: 1.5)
                    Rectangle().fill(theme.doneColor).frame(width: 4, height: 1.5)
                }
                Text(L10n.tr("免密反向 SSH", "Reverse SSH Relay"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if !controller.ghostHosts.isEmpty {
                HStack(spacing: 5) {
                    HStack(spacing: 2) {
                        Rectangle().fill(theme.cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                        Rectangle().fill(theme.cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                        Rectangle().fill(theme.cyanColor.opacity(0.75)).frame(width: 3, height: 1.5)
                    }
                    Text(L10n.tr("外围 1 跳直连机", "Discovered 1-Hop Host"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func noticePill(_ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(theme.doneColor).frame(width: 5.5, height: 5.5)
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
        .background(theme.cardBg, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.doneColor.opacity(0.35), lineWidth: 1))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 6, y: 2)
    }

    // MARK: - 5. Bottom Docked Sheet Router

    @ViewBuilder
    private func bottomDockedSheet(nowMono: ContinuousClock.Instant) -> some View {
        if let gid = selectedGhostId,
           let ghost = controller.ghostHosts.first(where: { $0.id == gid }) {
            GhostActivationSheet(
                controller: controller,
                ghost: ghost,
                persistToConfig: $persistActivatedToConfig,
                theme: theme,
                onDismiss: { selectedGhostId = nil }
            )
        } else if let draft = pendingDraft,
                  let consumer = controller.topology.node(id: draft.consumerId),
                  let provider = controller.topology.node(id: draft.providerId) {
            DraftRelaySheet(
                consumer: consumer,
                provider: provider,
                routePlan: controller.relayRoutePlan(consumerId: consumer.id, providerId: provider.id),
                ttl: Binding(
                    get: { pendingDraft?.ttl ?? .min30 },
                    set: { pendingDraft?.ttl = $0 }
                ),
                theme: theme,
                onSwap: {
                    withAnimation(.snappy(duration: 0.16)) {
                        pendingDraft = PendingDraft(consumerId: provider.id, providerId: consumer.id, ttl: draft.ttl)
                    }
                },
                onCreate: {
                    withAnimation(.snappy(duration: 0.2)) {
                        let createdId = controller.createRelay(consumerId: consumer.id, providerId: provider.id, ttl: draft.ttl)
                        pendingDraft = nil
                        selectedLinkId = createdId
                    }
                },
                onDismiss: { pendingDraft = nil }
            )
        } else if let sid = selectedLinkId,
                  let link = controller.links.first(where: { $0.id == sid }) {
            ActiveRelayInspectorSheet(
                controller: controller,
                link: link,
                nowMono: nowMono,
                theme: theme,
                copiedTag: $copiedTag,
                onCopy: copy,
                onSelectLink: { selectedLinkId = $0 }
            )
        } else if let srcId = selectedSourceId,
                  let node = controller.topology.node(id: srcId) {
            NodeQuickInspectorSheet(
                controller: controller,
                node: node,
                theme: theme,
                onDismiss: { selectedSourceId = nil }
            )
        }
    }

    // MARK: - 6. Interaction Helpers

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
        if controller.areSamePhysicalMachine(consumerId, providerId) {
            controller.showNotice(L10n.tr("所选节点指向同一台物理设备，无需建立反向 SSH", "Selected nodes point to the same physical machine"))
            return
        }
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
