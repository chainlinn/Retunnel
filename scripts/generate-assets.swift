#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generates:
// 1. Retunnel macOS AppIcon (.iconset -> iconutil builds AppIcon.icns)
// 2. Classic drag-to-Applications DMG background (660x400 @2x = 1320x800 PNG @ 144 DPI)

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: generate-assets <out-appicon.icns> <dmg-bg.png> [version]\n", stderr)
    exit(1)
}

let icnsPath = URL(fileURLWithPath: args[1])
let dmgBgPath = URL(fileURLWithPath: args[2])
let version = args.count >= 4 ? args[3] : "0.1.1"

let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func renderPNGData(pixelWidth: Int, pixelHeight: Int, dpi: Double, draw: (CGContext, CGSize) -> Void) throws -> Data {
    guard let cg = CGContext(
        data: nil,
        width: pixelWidth,
        height: pixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: srgbSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "AssetGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
    }

    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(cgContext: cg, flipped: false)
    NSGraphicsContext.current = nsCtx
    draw(cg, CGSize(width: pixelWidth, height: pixelHeight))
    nsCtx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    let out = NSMutableData()
    guard let image = cg.makeImage(),
          let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "AssetGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }

    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "AssetGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
    return out as Data
}

func renderPNG(pixelWidth: Int, pixelHeight: Int, dpi: Double, to url: URL, draw: (CGContext, CGSize) -> Void) throws {
    let data = try renderPNGData(pixelWidth: pixelWidth, pixelHeight: pixelHeight, dpi: dpi, draw: draw)
    try data.write(to: url)
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: srgbSpace, components: [r, g, b, a])!
}

// MARK: - 1. App Icon (macOS squircle topology emblem)

func drawAppIcon(ctx: CGContext, size: CGSize) {
    let w = size.width
    let h = size.height
    let pad = w * 0.088 // Apple macOS icon inset grid (~90px on 1024)
    let tile = CGRect(x: pad, y: pad, width: w - pad * 2, height: h - pad * 2)
    let cornerRadius = tile.width * 0.225

    // Subtle outer drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -w * 0.018), blur: w * 0.036, color: rgba(0, 0, 0, 0.38))
    let tilePath = CGPath(roundedRect: tile, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.addPath(tilePath)
    ctx.setFillColor(rgba(0.06, 0.09, 0.14, 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle tile
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Deep obsidian-slate vertical gradient
    let bgColors = [rgba(0.105, 0.155, 0.235, 1), rgba(0.052, 0.078, 0.125, 1)] as CFArray
    if let grad = CGGradient(colorsSpace: srgbSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: w * 0.5, y: tile.maxY), end: CGPoint(x: w * 0.5, y: tile.minY), options: [])
    }

    // Soft radial emerald-cyan ambient glow behind the reverse tunnel arc
    let glowColors = [
        rgba(0.14, 0.86, 0.65, 0.25),
        rgba(0.12, 0.58, 0.94, 0.09),
        rgba(0.05, 0.08, 0.13, 0.0)
    ] as CFArray
    if let rg = CGGradient(colorsSpace: srgbSpace, colors: glowColors, locations: [0.0, 0.48, 1.0]) {
        ctx.drawRadialGradient(
            rg,
            startCenter: CGPoint(x: w * 0.50, y: h * 0.44),
            startRadius: 0,
            endCenter: CGPoint(x: w * 0.50, y: h * 0.44),
            endRadius: tile.width * 0.56,
            options: []
        )
    }

    // Faint architectural coordinate dots
    ctx.setFillColor(rgba(1, 1, 1, 0.06))
    let gridStep = tile.width / 8.0
    for gx in 1...7 {
        for gy in 1...7 {
            let px = tile.minX + CGFloat(gx) * gridStep
            let py = tile.minY + CGFloat(gy) * gridStep
            let r = w * 0.0042
            ctx.fillEllipse(in: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2))
        }
    }

    // Precision node centers: Left = Origin/Local, Right = Remote target
    let leftNode = CGPoint(x: w * 0.285, y: h * 0.545)
    let rightNode = CGPoint(x: w * 0.715, y: h * 0.545)
    let outerR = w * 0.076

    // Upper calm forward SSH hop arc (dashed cool blue-slate, left -> right with subtle chevron)
    let fwdStart = CGPoint(x: leftNode.x + outerR * 0.68, y: leftNode.y + outerR * 0.92)
    let fwdEnd = CGPoint(x: rightNode.x - outerR * 0.82, y: rightNode.y + outerR * 1.02)
    let fwdCtrl = CGPoint(x: w * 0.50, y: h * 0.81)
    ctx.saveGState()
    let upperArc = CGMutablePath()
    upperArc.move(to: fwdStart)
    upperArc.addQuadCurve(to: fwdEnd, control: fwdCtrl)
    ctx.addPath(upperArc)
    ctx.setStrokeColor(rgba(0.62, 0.76, 0.94, 0.44))
    ctx.setLineWidth(w * 0.021)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [w * 0.032, w * 0.028])
    ctx.strokePath()

    // Subtle right-pointing chevron at fwdEnd
    let ftx = fwdEnd.x - fwdCtrl.x
    let fty = fwdEnd.y - fwdCtrl.y
    let ftLen = hypot(ftx, fty)
    let fux = ftx / ftLen
    let fuy = fty / ftLen
    let fpx = -fuy
    let fpy = fux
    let fWingLen = w * 0.042
    let fWingSpread = w * 0.028
    let fArrow = CGMutablePath()
    fArrow.move(to: CGPoint(x: fwdEnd.x - fux * fWingLen + fpx * fWingSpread, y: fwdEnd.y - fuy * fWingLen + fpy * fWingSpread))
    fArrow.addLine(to: fwdEnd)
    fArrow.addLine(to: CGPoint(x: fwdEnd.x - fux * fWingLen - fpx * fWingSpread, y: fwdEnd.y - fuy * fWingLen - fpy * fWingSpread))
    ctx.addPath(fArrow)
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Lower hero reverse tunnel arc (bold glowing emerald -> cyan, sweeping right -> left with clean gap before leftNode!)
    let revStart = CGPoint(x: rightNode.x - outerR * 0.48, y: rightNode.y - outerR * 0.98)
    let revEnd = CGPoint(x: leftNode.x + outerR * 0.95, y: leftNode.y - outerR * 1.48)
    let revCtrl = CGPoint(x: w * 0.51, y: h * 0.17)

    let lowerArc = CGMutablePath()
    lowerArc.move(to: revStart)
    lowerArc.addQuadCurve(to: revEnd, control: revCtrl)

    // Soft outer halo on reverse arc
    ctx.saveGState()
    ctx.addPath(lowerArc)
    ctx.setStrokeColor(rgba(0.16, 0.88, 0.65, 0.28))
    ctx.setLineWidth(w * 0.095)
    ctx.setLineCap(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp gradient-filled reverse arc stroke
    ctx.saveGState()
    ctx.addPath(lowerArc)
    ctx.setLineWidth(w * 0.044)
    ctx.setLineCap(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let arcColors = [rgba(0.22, 0.95, 0.67, 1), rgba(0.22, 0.78, 0.98, 1)] as CFArray
    if let ag = CGGradient(colorsSpace: srgbSpace, colors: arcColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(ag, start: revStart, end: revEnd, options: [])
    }
    ctx.restoreGState()

    // Precision arrowhead at revEnd pointing cleanly toward leftNode without overlapping ring
    let tx = revEnd.x - revCtrl.x
    let ty = revEnd.y - revCtrl.y
    let tLen = hypot(tx, ty)
    let ux = tx / tLen
    let uy = ty / tLen
    let px = -uy
    let py = ux
    let tip = CGPoint(x: revEnd.x + ux * w * 0.014, y: revEnd.y + uy * w * 0.014)
    let wingLen = w * 0.078
    let wingSpread = w * 0.052
    let wing1 = CGPoint(x: tip.x - ux * wingLen + px * wingSpread, y: tip.y - uy * wingLen + py * wingSpread)
    let wing2 = CGPoint(x: tip.x - ux * wingLen - px * wingSpread, y: tip.y - uy * wingLen - py * wingSpread)

    ctx.saveGState()
    let arrowPath = CGMutablePath()
    arrowPath.move(to: wing1)
    arrowPath.addLine(to: tip)
    arrowPath.addLine(to: wing2)
    ctx.addPath(arrowPath)
    ctx.setStrokeColor(rgba(0.24, 0.80, 0.99, 1))
    ctx.setLineWidth(w * 0.042)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Draw the two precision node discs
    func drawNode(center: CGPoint, coreColor: CGColor, ringColor: CGColor, haloColor: CGColor) {
        let innerR = w * 0.036

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: w * 0.034, color: haloColor)
        ctx.setFillColor(rgba(0.085, 0.125, 0.195, 1))
        ctx.fillEllipse(in: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2))
        ctx.setStrokeColor(ringColor)
        ctx.setLineWidth(w * 0.023)
        ctx.strokeEllipse(in: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2))
        ctx.restoreGState()

        ctx.setFillColor(coreColor)
        ctx.fillEllipse(in: CGRect(x: center.x - innerR, y: center.y - innerR, width: innerR * 2, height: innerR * 2))
    }

    drawNode(
        center: leftNode,
        coreColor: rgba(0.94, 0.98, 1.0, 1),
        ringColor: rgba(0.32, 0.78, 1.0, 1),
        haloColor: rgba(0.32, 0.78, 1.0, 0.52)
    )
    drawNode(
        center: rightNode,
        coreColor: rgba(0.24, 0.95, 0.68, 1),
        ringColor: rgba(0.20, 0.90, 0.64, 0.98),
        haloColor: rgba(0.20, 0.90, 0.64, 0.52)
    )

    // Subtle top glass rim highlight
    ctx.addPath(tilePath)
    ctx.setStrokeColor(rgba(1, 1, 1, 0.16))
    ctx.setLineWidth(w * 0.010)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - 2. Classic macOS DMG Background (660x400 @2x = 1320x800 @ 144 DPI)

func drawDMGBackground(ctx: CGContext, size: CGSize) {
    let w = size.width
    let h = size.height

    // Clean warm-alabaster Apple-style installer background
    let bg = [rgba(0.968, 0.974, 0.984, 1), rgba(0.926, 0.939, 0.958, 1)] as CFArray
    if let grad = CGGradient(colorsSpace: srgbSpace, colors: bg, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: w * 0.5, y: h), end: CGPoint(x: w * 0.5, y: 0), options: [])
    }

    // Subtle coordinate dot grid
    ctx.setFillColor(rgba(0.18, 0.26, 0.38, 0.065))
    let step: CGFloat = 44
    var y: CGFloat = 22
    while y < h {
        var x: CGFloat = 22
        while x < w {
            ctx.fillEllipse(in: CGRect(x: x - 1.6, y: y - 1.6, width: 3.2, height: 3.2))
            x += step
        }
        y += step
    }

    // Finder icon centers: Retunnel.app at {180, 200}, Applications at {480, 200}
    // In @2x Quartz coordinates (y from bottom): padY = 800 - 200*2 = 400
    let padY = h - 400.0

    // Soft ambient emerald-cyan whisper behind center arrow
    let centerGlow = [rgba(0.14, 0.78, 0.62, 0.10), rgba(0.14, 0.78, 0.62, 0.0)] as CFArray
    if let rg = CGGradient(colorsSpace: srgbSpace, colors: centerGlow, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            rg,
            startCenter: CGPoint(x: w * 0.5, y: padY + 8),
            startRadius: 0,
            endCenter: CGPoint(x: w * 0.5, y: padY + 8),
            endRadius: 210,
            options: []
        )
    }

    // Two clean frosted landing pads
    for cx in [360.0, 960.0] {
        let r = CGRect(x: cx - 130, y: padY - 130, width: 260, height: 260)
        let p = CGPath(roundedRect: r, cornerWidth: 48, cornerHeight: 48, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 18, color: rgba(0.08, 0.14, 0.24, 0.06))
        ctx.addPath(p)
        ctx.setFillColor(rgba(1, 1, 1, 0.68))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(p)
        ctx.setStrokeColor(rgba(0.16, 0.25, 0.38, 0.11))
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Graceful arched emerald->cyan drag-from-A-to-B arrow echoing Retunnel's topology gesture
    let aStart = CGPoint(x: 540, y: padY - 4)
    let aEnd = CGPoint(x: 780, y: padY - 4)
    let aCtrl = CGPoint(x: 660, y: padY + 46)

    let arcPath = CGMutablePath()
    arcPath.move(to: aStart)
    arcPath.addQuadCurve(to: CGPoint(x: aEnd.x - 8, y: aEnd.y + 3), control: aCtrl)

    ctx.saveGState()
    ctx.addPath(arcPath)
    ctx.setLineWidth(9)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [20, 15])
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let arrowGrad = [rgba(0.14, 0.72, 0.54, 0.92), rgba(0.14, 0.62, 0.86, 0.95)] as CFArray
    if let ag = CGGradient(colorsSpace: srgbSpace, colors: arrowGrad, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(ag, start: aStart, end: aEnd, options: [])
    }
    ctx.restoreGState()

    // Tangent-aligned arrowhead at aEnd
    let dtx = aEnd.x - aCtrl.x
    let dty = aEnd.y - aCtrl.y
    let dtLen = hypot(dtx, dty)
    let dux = dtx / dtLen
    let duy = dty / dtLen
    let dpx = -duy
    let dpy = dux
    let dWingLen: CGFloat = 34
    let dWingSpread: CGFloat = 24
    ctx.saveGState()
    let head = CGMutablePath()
    head.move(to: CGPoint(x: aEnd.x - dux * dWingLen + dpx * dWingSpread, y: aEnd.y - duy * dWingLen + dpy * dWingSpread))
    head.addLine(to: aEnd)
    head.addLine(to: CGPoint(x: aEnd.x - dux * dWingLen - dpx * dWingSpread, y: aEnd.y - duy * dWingLen - dpy * dWingSpread))
    ctx.addPath(head)
    ctx.setStrokeColor(rgba(0.14, 0.62, 0.86, 0.95))
    ctx.setLineWidth(9)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Title & instructions
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 44, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.09, green: 0.13, blue: 0.20, alpha: 1)
    ]
    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 23, weight: .regular),
        .foregroundColor: NSColor(srgbRed: 0.34, green: 0.41, blue: 0.49, alpha: 1)
    ]
    let footAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 19, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.44, green: 0.50, blue: 0.58, alpha: 0.88)
    ]

    func drawCentered(_ text: String, attrs: [NSAttributedString.Key: Any], y: CGFloat) {
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let sz = attrStr.size()
        attrStr.draw(at: NSPoint(x: (w - sz.width) / 2.0, y: y))
    }

    drawCentered("Retunnel", attrs: titleAttrs, y: h - 98)
    drawCentered("拖移 Retunnel 到「应用程序」文件夹即可安装", attrs: subAttrs, y: h - 140)
    drawCentered("v\(version) · Pure-SSH Zero-Intrusion Reverse Relay", attrs: footAttrs, y: 40)
}

// MARK: - Emit Files

func appendBE32(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Multi-resolution Apple ICNS (modern PNG-backed OSTypes supported since OS X 10.7+)
let icnsEntries: [(String, Int, Double)] = [
    ("icp4", 16, 72.0),   // 16x16 @1x
    ("ic11", 32, 144.0),  // 16x16 @2x
    ("icp5", 32, 72.0),   // 32x32 @1x
    ("ic12", 64, 144.0),  // 32x32 @2x
    ("ic07", 128, 72.0),  // 128x128 @1x
    ("ic13", 256, 144.0), // 128x128 @2x
    ("ic08", 256, 72.0),  // 256x256 @1x
    ("ic14", 512, 144.0), // 256x256 @2x
    ("ic09", 512, 72.0),  // 512x512 @1x
    ("ic10", 1024, 144.0) // 512x512 @2x
]

var icnsBody = Data()
var cache: [String: Data] = [:]
for (ostype, px, dpi) in icnsEntries {
    let key = "\(px)-\(Int(dpi))"
    let pngData: Data
    if let existing = cache[key] {
        pngData = existing
    } else {
        pngData = try renderPNGData(pixelWidth: px, pixelHeight: px, dpi: dpi, draw: drawAppIcon)
        cache[key] = pngData
    }
    icnsBody.append(contentsOf: ostype.utf8)
    appendBE32(UInt32(8 + pngData.count), to: &icnsBody)
    icnsBody.append(pngData)
}

var icnsFile = Data("icns".utf8)
appendBE32(UInt32(8 + icnsBody.count), to: &icnsFile)
icnsFile.append(icnsBody)

try FileManager.default.createDirectory(at: icnsPath.deletingLastPathComponent(), withIntermediateDirectories: true)
try icnsFile.write(to: icnsPath)

try FileManager.default.createDirectory(at: dmgBgPath.deletingLastPathComponent(), withIntermediateDirectories: true)
try renderPNG(pixelWidth: 1320, pixelHeight: 800, dpi: 144.0, to: dmgBgPath, draw: drawDMGBackground)

print("Generated AppIcon.icns (\(icnsFile.count) bytes, 10 representations) and DMG background (1320x800 @ 144 DPI)")
