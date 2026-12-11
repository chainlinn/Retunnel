import AppKit
import SwiftUI
import BackhopCore

private struct PendingDraft: Equatable {
    var consumerId: String
    var providerId: String
    var ttl: RelayTTL = .min30
}

struct TopologyCanvasView: View {
    @ObservedObject var controller: BackhopController

    @State private var positions: [String: CGPoint] = [:]
    @State private var canvasSize: CGSize = CGSize(width: 920, height: 560)
    @State private var selectedSourceId: String?
    @State private var draggingFromId: String?
    @State private var dragPoint: CGPoint?
    @State private var hoveredNodeId: String?
    @State private var pendingDraft: PendingDraft?
    @State private var selectedLinkId: String?
    @State private var copiedTag: String?

    private let nodeWidth: CGFloat = 158
    private let nodeHeight: CGFloat = 56

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider()
            GeometryReader { geo in
                ZStack {
                    dotGridBackground
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedSourceId = nil
                            selectedLinkId = nil
                            pendingDraft = nil
                        }

                    // Layer 1: Existing forward SSH config edges
                    staticEdgesLayer

                    // Layer 2: Active & connecting reverse SSH arcs
                    reverseArcsLayer

                    // Layer 3: Live elastic drag line while connecting two nodes
                    if let fromId = draggingFromId, let start = positions[fromId], let end = dragPoint {
                        liveDragArc(from: start, to: end)
                    }

                    // Layer 4: Draggable & connectable machine nodes
                    ForEach(controller.topology.nodes) { node in
                        if let pos = positions[node.id] {
                            nodeCard(node: node, pos: pos)
                        }
                    }

                    // Layer 5: Floating active-arc pills (clickable to inspect)
                    ForEach(controller.links) { link in
                        if let from = positions[link.consumerId], let to = positions[link.providerId] {
                            let mid = arcMidpoint(from: from, to: to, lift: arcLift(for: link))
                            arcPill(link: link)
                                .position(mid)
                        }
                    }

                    // Bottom floating glass inspector / creation card
                    VStack {
                        Spacer()
                        bottomOverlay
                            .padding(.bottom, 16)
                            .padding(.horizontal, 20)
                    }
                }
                .coordinateSpace(name: "canvas")
                .onExitCommand {
                    selectedSourceId = nil
                    pendingDraft = nil
                    selectedLinkId = nil
                }
                .onAppear {
                    canvasSize = geo.size
                    recomputeLayout(in: geo.size, force: positions.isEmpty)
                }
                .onChange(of: geo.size) { _, newSize in
                    canvasSize = newSize
                    if positions.isEmpty {
                        recomputeLayout(in: newSize, force: true)
                    }
                }
                .onChange(of: controller.topology) { _, _ in
                    recomputeLayout(in: canvasSize, force: false)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Top Toolbar

    private var topToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("Backhop")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("· 纯 SSH 反向借道")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(toolbarHint)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            Button {
                controller.probeAllNodes()
            } label: {
                Label("测延迟", systemImage: "waveform.path.ecg")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                controller.reloadConfig()
                recomputeLayout(in: canvasSize, force: true)
            } label: {
                Label("刷新配置", systemImage: "arrow.clockwise")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if !controller.activeLinks.isEmpty {
                Button(role: .destructive) {
                    controller.killAll()
                    selectedLinkId = nil
                } label: {
                    Label("全部断开 (\(controller.activeLinks.count))", systemImage: "bolt.slash.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var toolbarHint: String {
        if let srcId = selectedSourceId, let src = controller.topology.node(id: srcId) {
            return "已选「\(src.displayName)」— 再点目标节点建立反向 SSH（Esc 或点空白取消）"
        }
        if controller.topology.nodes.count <= 1 {
            return "未在 ~/.ssh/config 发现远程 Host，配置后点击「刷新配置」"
        }
        return "从节点右侧圆点拖线，或依次点选两台节点建立临时反向 SSH"
    }

    // MARK: - Canvas Layers

    private var dotGridBackground: some View {
        Canvas { ctx, size in
            let step: CGFloat = 24
            let dotColor = Color.primary.opacity(0.085)
            var y: CGFloat = 12
            while y < size.height {
                var x: CGFloat = 12
                while x < size.width {
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)),
                        with: .color(dotColor)
                    )
                    x += step
                }
                y += step
            }
        }
    }

    private var staticEdgesLayer: some View {
        Canvas { ctx, _ in
            for edge in controller.topology.staticEdges {
                guard let from = positions[edge.from], let to = positions[edge.to] else { continue }
                var path = Path()
                path.move(to: from)
                let dx = max(48, abs(to.x - from.x) * 0.42)
                let c1 = CGPoint(x: from.x + (to.x >= from.x ? dx : -dx), y: from.y)
                let c2 = CGPoint(x: to.x - (to.x >= from.x ? dx : -dx), y: to.y)
                path.addCurve(to: to, control1: c1, control2: c2)
                ctx.stroke(
                    path,
                    with: .color(Color.primary.opacity(0.16)),
                    style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }

    private var reverseArcsLayer: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: controller.activeLinks.isEmpty)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10.0) * 28.0)
            Canvas { ctx, _ in
                for link in controller.links {
                    guard let from = positions[link.consumerId], let to = positions[link.providerId] else { continue }
                    let lift = arcLift(for: link)
                    let path = curvedArcPath(from: from, to: to, lift: lift)
                    let isSelected = selectedLinkId == link.id
                    let low = link.isLowTTL(at: controller.now)
                    let strokeColor: Color
                    switch link.state {
                    case .active: strokeColor = low ? .orange : .green
                    case .connecting: strokeColor = .blue
                    case .failed: strokeColor = .red
                    case .stopping: strokeColor = .gray
                    }

                    // Soft glow under active arc
                    if link.state == .active {
                        ctx.stroke(
                            path,
                            with: .color(strokeColor.opacity(isSelected ? 0.28 : 0.16)),
                            style: StrokeStyle(lineWidth: isSelected ? 7.5 : 5.5, lineCap: .round)
                        )
                    }

                    let dash: [CGFloat] = link.state == .active ? [8, 6] : [4, 5]
                    ctx.stroke(
                        path,
                        with: .color(strokeColor.opacity(isSelected ? 1.0 : 0.88)),
                        style: StrokeStyle(
                            lineWidth: isSelected ? 2.6 : 2.1,
                            lineCap: .round,
                            dash: dash,
                            dashPhase: link.state.isLive ? phase : 0
                        )
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func liveDragArc(from: CGPoint, to: CGPoint) -> some View {
        Canvas { ctx, _ in
            let path = curvedArcPath(from: from, to: to, lift: -36)
            ctx.stroke(
                path,
                with: .color(Color.accentColor.opacity(0.85)),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [6, 5])
            )
        }
        .allowsHitTesting(false)
    }

    // MARK: - Nodes & Arc Pills

    @ViewBuilder
    private func nodeCard(node: SSHNode, pos: CGPoint) -> some View {
        let isSelected = selectedSourceId == node.id
        let isDropTarget = draggingFromId != nil && draggingFromId != node.id && hoveredNodeId == node.id
        let probe = controller.probeStates[node.id] ?? .unknown

        ZStack(alignment: .trailing) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(node.isLocal ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
                        .frame(width: 32, height: 32)
                    Image(systemName: node.isLocal ? "laptopcomputer" : (node.proxyJumpChain.isEmpty ? "server.rack" : "cpu"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(node.isLocal ? Color.accentColor : Color.primary.opacity(0.85))
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(node.displayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        probeBadge(probe, isLocal: node.isLocal)
                    }
                    Text(node.subtitle)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .frame(width: nodeWidth, height: nodeHeight)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        isDropTarget ? Color.green : (isSelected ? Color.accentColor : Color.primary.opacity(0.12)),
                        lineWidth: (isDropTarget || isSelected) ? 2 : 1
                    )
            )
            .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
            .onTapGesture {
                handleNodeTap(node)
            }
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        let nx = min(max(nodeWidth / 2 + 16, pos.x + value.translation.width), max(nodeWidth + 40, canvasSize.width - nodeWidth / 2 - 16))
                        let ny = min(max(nodeHeight / 2 + 16, pos.y + value.translation.height), max(nodeHeight + 40, canvasSize.height - nodeHeight / 2 - 80))
                        positions[node.id] = CGPoint(x: nx, y: ny)
                    }
            )

            // Right-side connect handle (drag from here to any target node to draw reverse SSH arc)
            if !node.isLocal {
                Circle()
                    .fill(draggingFromId == node.id ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                    .frame(width: 14, height: 14)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.8)
                    )
                    .offset(x: 7)
                    .help("拖到目标节点，让 \(node.displayName) 反向 SSH 连回目标")
                    .gesture(
                        DragGesture(minimumDistance: 2, coordinateSpace: .named("canvas"))
                            .onChanged { value in
                                draggingFromId = node.id
                                dragPoint = value.location
                                hoveredNodeId = hitTestNode(at: value.location, excluding: node.id)
                            }
                            .onEnded { value in
                                let target = hitTestNode(at: value.location, excluding: node.id)
                                draggingFromId = nil
                                dragPoint = nil
                                hoveredNodeId = nil
                                if let targetId = target {
                                    openDraft(consumerId: node.id, providerId: targetId)
                                }
                            }
                    )
            }
        }
        .position(pos)
    }

    @ViewBuilder
    private func probeBadge(_ state: NodeProbeState, isLocal: Bool) -> some View {
        if isLocal {
            Circle().fill(Color.green).frame(width: 6, height: 6)
        } else {
            switch state {
            case .unknown:
                EmptyView()
            case .probing:
                ProgressView().controlSize(.mini).scaleEffect(0.6)
            case .reachable(let rtt):
                Text("\(rtt)ms")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.green)
            case .unreachable:
                Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
            }
        }
    }

    @ViewBuilder
    private func arcPill(link: RelayLink) -> some View {
        let low = link.isLowTTL(at: controller.now)
        let isSelected = selectedLinkId == link.id
        let tint: Color = {
            switch link.state {
            case .active: return low ? .orange : .green
            case .connecting: return .blue
            case .failed: return .red
            case .stopping: return .gray
            }
        }()

        Button {
            pendingDraft = nil
            selectedSourceId = nil
            selectedLinkId = (selectedLinkId == link.id) ? nil : link.id
        } label: {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6)
                if let port = link.remotePort, link.state == .active {
                    Text(":\(port) · \(link.formattedRemaining(at: controller.now))")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                } else if case .connecting = link.state {
                    Text("连接中…")
                        .font(.system(size: 10.5, weight: .medium))
                } else if case .failed = link.state {
                    Text("失败")
                        .font(.system(size: 10.5, weight: .semibold))
                } else {
                    Text("断开中")
                        .font(.system(size: 10.5))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(isSelected ? 0.95 : 0.45), lineWidth: isSelected ? 1.6 : 1)
            )
            .shadow(color: Color.black.opacity(0.10), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Floating Sheet (Draft Creation or Active Link Inspector)

    @ViewBuilder
    private var bottomOverlay: some View {
        if let draft = pendingDraft,
           let consumer = controller.topology.node(id: draft.consumerId),
           let provider = controller.topology.node(id: draft.providerId) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("让")
                            .foregroundStyle(.secondary)
                        Text(consumer.displayName)
                            .fontWeight(.semibold)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                        Text("反向 SSH 连回")
                            .foregroundStyle(.secondary)
                        Text(provider.displayName)
                            .fontWeight(.semibold)
                    }
                    .font(.system(size: 12.5))

                    Text("仅在 \(consumer.displayName) 监听 127.0.0.1 临时端口 · 到期自动回收 · 0 残留")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                if !provider.isLocal {
                    Button {
                        pendingDraft = PendingDraft(consumerId: provider.id, providerId: consumer.id, ttl: draft.ttl)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("对调方向")
                }

                Picker("", selection: Binding(
                    get: { draft.ttl },
                    set: { pendingDraft?.ttl = $0 }
                )) {
                    ForEach(RelayTTL.allCases) { ttl in
                        Text(ttl.label).tag(ttl)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 176)

                Button("取消") {
                    pendingDraft = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button("建立反向 SSH") {
                    controller.createRelay(consumerId: consumer.id, providerId: provider.id, ttl: draft.ttl)
                    pendingDraft = nil
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.regular)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 14, y: 6)
        } else if let selId = selectedLinkId,
                  let link = controller.links.first(where: { $0.id == selId }) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("\(link.consumerName) ⇢ \(link.providerName)")
                            .font(.system(size: 12.5, weight: .semibold))
                        if link.state == .active {
                            Text("剩余 \(link.formattedRemaining(at: controller.now))")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(link.isLowTTL(at: controller.now) ? .orange : .green)
                        }
                    }
                    if case .failed(let reason) = link.state {
                        Text(reason)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    } else if let cmd = link.sshCommand {
                        Text(cmd)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else if case .connecting(let stage) = link.state {
                        Text(stage)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if let sshCmd = link.sshCommand, let scpCmd = link.scpCommand {
                    Button(copiedTag == "ssh-\(link.id)" ? "已复制 SSH ✓" : "复制 SSH") {
                        copy(sshCmd, tag: "ssh-\(link.id)")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(copiedTag == "scp-\(link.id)" ? "已复制 SCP ✓" : "复制 SCP") {
                        copy(scpCmd, tag: "scp-\(link.id)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("+30m") {
                        controller.extend(linkId: link.id, by: 1800)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if case .failed = link.state {
                    Button("重试") {
                        let cid = link.consumerId
                        let pid = link.providerId
                        selectedLinkId = nil
                        controller.createRelay(consumerId: cid, providerId: pid, ttl: .min30)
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
                        controller.disconnect(linkId: link.id)
                        selectedLinkId = nil
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 14, y: 6)
        }
    }

    // MARK: - Interaction & Geometry Helpers

    private func handleNodeTap(_ node: SSHNode) {
        selectedLinkId = nil
        if let srcId = selectedSourceId {
            if srcId == node.id {
                selectedSourceId = nil
                return
            }
            // If user clicked This Mac first then a remote node, interpret as remote -> This Mac seamlessly!
            if srcId == "local" && !node.isLocal {
                selectedSourceId = nil
                openDraft(consumerId: node.id, providerId: "local")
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
        selectedLinkId = nil
        if consumerId == "local" {
            // Seamlessly normalize so consumer is always a remote node
            pendingDraft = PendingDraft(consumerId: providerId, providerId: "local", ttl: .min30)
        } else {
            pendingDraft = PendingDraft(consumerId: consumerId, providerId: providerId, ttl: .min30)
        }
    }

    private func hitTestNode(at pt: CGPoint, excluding: String) -> String? {
        for node in controller.topology.nodes where node.id != excluding {
            guard let pos = positions[node.id] else { continue }
            let rect = CGRect(
                x: pos.x - nodeWidth / 2 - 8,
                y: pos.y - nodeHeight / 2 - 8,
                width: nodeWidth + 16,
                height: nodeHeight + 16
            )
            if rect.contains(pt) {
                return node.id
            }
        }
        return nil
    }

    private func arcLift(for link: RelayLink) -> CGFloat {
        // Slightly separate opposing arcs (B->C vs C->B) so they never overlap
        link.consumerId < link.providerId ? -54 : 54
    }

    private func curvedArcPath(from: CGPoint, to: CGPoint, lift: CGFloat) -> Path {
        var path = Path()
        path.move(to: from)
        let ctrl = arcControlPoint(from: from, to: to, lift: lift)
        path.addQuadCurve(to: to, control: ctrl)
        return path
    }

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
        // Quadratic Bezier at t = 0.5
        return CGPoint(
            x: 0.25 * from.x + 0.5 * c.x + 0.25 * to.x,
            y: 0.25 * from.y + 0.5 * c.y + 0.25 * to.y
        )
    }

    private func recomputeLayout(in size: CGSize, force: Bool) {
        let nodes = controller.topology.nodes
        guard !nodes.isEmpty else { return }

        // BFS depth from "local" along staticEdges
        var childrenByParent: [String: [String]] = [:]
        for e in controller.topology.staticEdges {
            childrenByParent[e.from, default: []].append(e.to)
        }
        var depth: [String: Int] = ["local": 0]
        var queue = ["local"]
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            let d = depth[cur] ?? 0
            for nxt in childrenByParent[cur] ?? [] where depth[nxt] == nil {
                depth[nxt] = d + 1
                queue.append(nxt)
            }
        }
        for n in nodes where depth[n.id] == nil {
            depth[n.id] = 1
        }

        let maxDepth = max(1, depth.values.max() ?? 1)
        var byLayer: [Int: [SSHNode]] = [:]
        for n in nodes {
            byLayer[depth[n.id] ?? 1, default: []].append(n)
        }

        let padX: CGFloat = 110
        let padTop: CGFloat = 68
        let padBottom: CGFloat = 110
        let usableW = max(360, size.width - padX * 2)
        let usableH = max(240, size.height - padTop - padBottom)

        var next = force ? [:] : positions
        for layer in 0...maxDepth {
            let group = byLayer[layer] ?? []
            guard !group.isEmpty else { continue }
            let x = padX + (maxDepth > 0 ? usableW * CGFloat(layer) / CGFloat(maxDepth) : 0)
            let count = group.count
            for (idx, node) in group.enumerated() {
                if !force && next[node.id] != nil { continue }
                let y: CGFloat
                if count == 1 {
                    y = padTop + usableH * 0.48
                } else {
                    y = padTop + usableH * (CGFloat(idx) / CGFloat(count - 1))
                }
                next[node.id] = CGPoint(x: x, y: y)
            }
        }
        // Prune removed nodes
        let liveIds = Set(nodes.map(\.id))
        positions = next.filter { liveIds.contains($0.key) }
    }

    private func copy(_ value: String, tag: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedTag = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedTag == tag { copiedTag = nil }
        }
    }
}
