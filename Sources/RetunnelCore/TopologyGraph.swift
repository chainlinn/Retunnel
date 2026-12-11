import CoreGraphics
import Foundation

/// Explicit hop-by-hop physical route summary for a reverse SSH relay `consumer ⇢ provider`
/// orchestrated from `This Mac`. Makes multi-hop paths 100% transparent before & after creation.
public struct RelayRoutePlan: Equatable, Sendable {
    public let consumerId: String
    public let providerId: String
    /// Physical nodes traversed from consumer back to This Mac (e.g. `["fnos", "company", "This Mac"]`).
    public let consumerLegLabels: [String]
    /// Physical nodes traversed from This Mac to provider (e.g. `["This Mac", "pve"]`).
    public let providerLegLabels: [String]
    /// Complete ordered path traversed by SSH traffic (e.g. `["fnos", "company", "This Mac", "pve"]`).
    public let fullPathLabels: [String]
    public let usesJumpCredential: Bool

    public var hopCount: Int {
        max(1, fullPathLabels.count - 1)
    }

    public var isLongPath: Bool {
        hopCount >= 3
    }

    public var formattedPath: String {
        fullPathLabels.joined(separator: " → ")
    }

    public init(
        consumerId: String,
        providerId: String,
        consumerLegLabels: [String],
        providerLegLabels: [String],
        fullPathLabels: [String],
        usesJumpCredential: Bool
    ) {
        self.consumerId = consumerId
        self.providerId = providerId
        self.consumerLegLabels = consumerLegLabels
        self.providerLegLabels = providerLegLabels
        self.fullPathLabels = fullPathLabels
        self.usesJumpCredential = usesJumpCredential
    }
}

public struct LayoutNode: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let subtitle: String
    public let iconName: String
    public let isLocal: Bool
    public let isGhost: Bool
    public let isMultiHop: Bool
    public let isActivatedGhost: Bool
    public let shortBadge: String?
    public let ring: Int
    public let parentId: String?
    public let w: CGFloat
    public let h: CGFloat
    public var cx: CGFloat
    public var cy: CGFloat

    public var x: CGFloat { cx - w / 2 }
    public var y: CGFloat { cy - h / 2 }
    public var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }

    public static func cursor(at point: CGPoint) -> LayoutNode {
        LayoutNode(
            id: "__cursor__", label: "", subtitle: "", iconName: "",
            isLocal: false, isGhost: false, isMultiHop: false, isActivatedGhost: false,
            shortBadge: nil, ring: 0, parentId: nil,
            w: 0, h: 0, cx: point.x, cy: point.y
        )
    }
}

public struct OrbitRing: Identifiable, Equatable, Sendable {
    public let id: String
    public var cx: CGFloat
    public var cy: CGFloat
    public let rx: CGFloat
    public let ry: CGFloat
    public let primary: Bool
}

public struct CubicArc: Equatable, Sendable {
    public let sx: CGFloat
    public let sy: CGFloat
    public let c1x: CGFloat
    public let c1y: CGFloat
    public let c2x: CGFloat
    public let c2y: CGFloat
    public let ex: CGFloat
    public let ey: CGFloat
    public let mid: CGPoint
}

public struct StructuralEdgeLayout: Identifiable, Equatable, Sendable {
    public let from: LayoutNode
    public let to: LayoutNode
    public let isGhost: Bool

    public var id: String { "\(from.id)->\(to.id)" }
}

public struct ComputedTopologyGraph: Equatable, Sendable {
    public let nodes: [LayoutNode]
    public let byId: [String: LayoutNode]
    public let orbitRings: [OrbitRing]
    public let structuralEdges: [StructuralEdgeLayout]
}

/// Pure, deterministic topology graph semantics + Anytime Star-of-Stars geometry engine.
public enum TopologyGraph {
    public static let hubSize = CGSize(width: 168, height: 52)
    public static let nodeSize = CGSize(width: 168, height: 48)
    public static let ghostSize = CGSize(width: 162, height: 44)

    /// Resolves the ordered upstream chain from `This Mac` down to `nodeId` (e.g. `[local, company, fnos]`).
    public static func upstreamChain(in topology: SSHTopology, to nodeId: String) -> [SSHNode] {
        let byId = Dictionary(uniqueKeysWithValues: topology.nodes.map { ($0.id, $0) })
        guard let target = byId[nodeId] else { return [] }
        if target.isLocal { return [target] }

        var parentByChild: [String: String] = [:]
        for e in topology.staticEdges {
            if parentByChild[e.to] == nil {
                parentByChild[e.to] = e.from
            }
        }

        var rev: [SSHNode] = [target]
        var visited = Set<String>([target.id])
        var cursor = target.id
        while let parentId = parentByChild[cursor], !visited.contains(parentId), let parent = byId[parentId] {
            visited.insert(parentId)
            rev.append(parent)
            if parent.isLocal { break }
            cursor = parentId
        }
        if rev.last?.isLocal != true, let local = byId[SSHNode.localNodeID] {
            rev.append(local)
        }
        return rev.reversed()
    }

    /// Computes the exact physical hop-by-hop data path for a reverse SSH relay `consumer ⇢ provider`.
    public static func planRelayRoute(
        topology: SSHTopology,
        consumerId: String,
        providerId: String
    ) -> RelayRoutePlan? {
        guard consumerId != providerId,
              let consumer = topology.node(id: consumerId),
              let provider = topology.node(id: providerId),
              !consumer.isLocal else {
            return nil
        }

        let consumerChain = upstreamChain(in: topology, to: consumerId)
        let providerChain = upstreamChain(in: topology, to: providerId)
        let consumerLeg = Array(consumerChain.reversed().map(\.displayName))
        let providerLeg = providerChain.map(\.displayName)

        var full = consumerLeg
        if let firstProv = providerLeg.first, full.last == firstProv {
            full.append(contentsOf: providerLeg.dropFirst())
        } else {
            full.append(contentsOf: providerLeg)
        }

        let usesJumpCred: Bool = {
            if case .activatedJumpCredential = consumer.accessMode { return true }
            if case .activatedJumpCredential = provider.accessMode { return true }
            return false
        }()

        return RelayRoutePlan(
            consumerId: consumerId,
            providerId: providerId,
            consumerLegLabels: consumerLeg,
            providerLegLabels: providerLeg,
            fullPathLabels: full,
            usesJumpCredential: usesJumpCred
        )
    }

    /// Returns all structural edge IDs that belong to `focalId`'s upstream path back to `This Mac`
    /// PLUS its immediate downstream children (solid + outer ghost hosts) for crisp hover illumination.
    public static func illuminatedEdgeIds(
        in graph: ComputedTopologyGraph,
        focalId: String
    ) -> Set<String> {
        var ids = Set<String>()
        // 1. Downstream edges directly leaving focalId
        for e in graph.structuralEdges where e.from.id == focalId {
            ids.insert(e.id)
        }
        // 2. Upstream path walking parentId back to This Mac
        var cursor = focalId
        var visited = Set<String>([focalId])
        while let node = graph.byId[cursor], let pid = node.parentId, !visited.contains(pid) {
            ids.insert("\(pid)->\(cursor)")
            visited.insert(pid)
            cursor = pid
        }
        return ids
    }

    /// Star-of-Stars center-outward layout with weighted Ring-1 sectors, Ring-2/3 fans,
    /// 8-pass pairwise anti-overlap repulsion, and 72% smart auto-framing.
    public static func buildStarOfStarsLayout(
        topology: SSHTopology,
        ghosts: [DiscoveredGhostHost],
        in size: CGSize
    ) -> ComputedTopologyGraph {
        let solidNodes = topology.nodes
        let localID = SSHNode.localNodeID
        let solidIds = Set(solidNodes.map(\.id))

        var parentBySolid: [String: String] = [:]
        var childrenBySolid: [String: [SSHNode]] = [:]
        for e in topology.staticEdges {
            if parentBySolid[e.to] == nil {
                parentBySolid[e.to] = e.from
            }
        }

        var direct: [SSHNode] = []
        var bridged: [SSHNode] = []
        for n in solidNodes where !n.isLocal {
            let p = parentBySolid[n.id]
            if let p, p != localID, solidIds.contains(p) {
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

        func childCount(of nodeId: String) -> Int {
            (childrenBySolid[nodeId]?.count ?? 0) + (ghostsByParent[nodeId]?.count ?? 0)
        }

        // Busiest jump host sits cleanly at angle 0 (Right) so its subtree opens into spacious right canvas.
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
                id: local.id, label: local.displayName, subtitle: L10n.tr("本机中枢", "Local Hub"), iconName: "laptopcomputer",
                isLocal: true, isGhost: false, isMultiHop: false, isActivatedGhost: false, shortBadge: nil,
                ring: 0, parentId: nil, w: hubSize.width, h: hubSize.height, cx: 0, cy: 0
            ))
        }

        let hasOuter = !bridged.isEmpty || !ghosts.isEmpty
        let directCount = direct.count
        let r1x: CGFloat = directCount == 1 ? 220 : (hasOuter ? 220 : 248)
        let r1y: CGFloat = directCount == 1 ? 0 : (hasOuter ? 152 : 170)

        if directCount >= 2 {
            orbitRings.append(OrbitRing(id: "ring-center", cx: 0, cy: 0, rx: r1x, ry: r1y, primary: true))
        }

        let weights: [CGFloat] = direct.map { n in
            let c = childCount(of: n.id)
            return c > 0 ? max(1.85, CGFloat(c) * 0.94) : 1.0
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
                w: nodeSize.width, h: nodeSize.height, cx: cx, cy: cy
            ))
            directMeta[n.id] = (cx, cy, theta, span)
        }

        // Fan Ring-2 solid children + ghost hosts around each Ring-1 jump hub
        for parent in direct {
            let solidKids = (childrenBySolid[parent.id] ?? []).sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            let ghostKids = (ghostsByParent[parent.id] ?? []).sorted {
                $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending
            }
            let totalKids = solidKids.count + ghostKids.count
            guard totalKids > 0, let meta = directMeta[parent.id] else { continue }

            let childRx: CGFloat = totalKids >= 5 ? 258 : 224
            let childRy: CGFloat = totalKids >= 5 ? 218 : 178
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
                    w: nodeSize.width, h: nodeSize.height,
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
                    w: ghostSize.width, h: ghostSize.height,
                    cx: meta.cx + cos(theta) * childRx,
                    cy: meta.cy + sin(theta) * childRy
                ))
            }
        }

        // Place Ring-3+ solid nodes (e.g. multi-hop ProxyJump chains A -> B -> C) and Ring-3 ghosts
        var placedIds = Set(layoutNodes.map(\.id))
        let unplacedSolid = bridged.filter { !placedIds.contains($0.id) }
        if !unplacedSolid.isEmpty {
            for (idx, kid) in unplacedSolid.enumerated() {
                let curById = Dictionary(uniqueKeysWithValues: layoutNodes.map { ($0.id, $0) })
                let pid = parentBySolid[kid.id]
                let p = pid.flatMap { curById[$0] }
                let baseAngle = p != nil ? atan2(p!.cy, p!.cx) : 0
                let theta = baseAngle + CGFloat(idx - unplacedSolid.count / 2) * 0.35
                let baseX = p?.cx ?? 0
                let baseY = p?.cy ?? 0
                layoutNodes.append(LayoutNode(
                    id: kid.id, label: kid.displayName, subtitle: kid.subtitle,
                    iconName: "point.topleft.down.to.point.bottomright.curvepath",
                    isLocal: false, isGhost: false, isMultiHop: true, isActivatedGhost: kid.accessMode.isActivatedGhost,
                    shortBadge: kid.accessMode.shortBadge, ring: 3, parentId: pid ?? localID,
                    w: nodeSize.width, h: nodeSize.height,
                    cx: baseX + cos(theta) * 215,
                    cy: baseY + sin(theta) * 168
                ))
                placedIds.insert(kid.id)
            }
        }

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
                    w: ghostSize.width, h: ghostSize.height,
                    cx: baseX + cos(theta) * 212,
                    cy: baseY + sin(theta) * 166
                ))
            }
        }

        // 8-pass pairwise repulsion so cards never collide regardless of host/ghost count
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

        // Smart 72% bounding-box auto-framing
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
        var structuralEdges: [StructuralEdgeLayout] = []
        for n in layoutNodes {
            if let pid = n.parentId, let p = byId[pid] {
                structuralEdges.append(StructuralEdgeLayout(from: p, to: n, isGhost: n.isGhost))
            }
        }

        return ComputedTopologyGraph(
            nodes: layoutNodes,
            byId: byId,
            orbitRings: orbitRings,
            structuralEdges: structuralEdges
        )
    }

    public static func trimToNodeRim(_ node: LayoutNode, towardX: CGFloat, towardY: CGFloat, pad: CGFloat = 4) -> CGPoint {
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

    public static func computeRadialArc(from: LayoutNode, to: LayoutNode, lift: CGFloat = 0, endPad: CGFloat = 6) -> CubicArc {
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

    public static func scoreArcObstacles(_ arc: CubicArc, fromId: String, toId: String, allNodes: [LayoutNode]) -> Int {
        guard allNodes.count > 2 else { return 0 }
        var hits = 0
        let pad: CGFloat = 14
        let pillHalfW: CGFloat = 44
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

    public static func computePeerArc(from: LayoutNode, to: LayoutNode, slotIndex: Int, allNodes: [LayoutNode]) -> CubicArc {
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
}
