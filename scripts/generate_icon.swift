import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments.filter { $0 != "--" }
let outDir = args.count > 1 ? args[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

/// Renders a 100% original macOS squircle App Icon for WLP MenuBar:
/// - Deep midnight-indigo to royal-violet glass canvas with subtle specular rim
/// - Top translucent menu bar strip with active anchor notch
/// - Elevated floating frosted glass aggregation pill below with crisp geometric app glyphs & W monogram mark
func renderIconPNG(px: Int) -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let s = CGFloat(px)
    let inset = s * 0.085
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = bgRect.width * 0.228
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 1. Soft ambient drop shadow behind icon squircle (macOS standard icon depth)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.04,
        color: CGColor(colorSpace: colorSpace, components: [0.06, 0.04, 0.16, 0.34])!
    )
    ctx.addPath(bgPath)
    ctx.setFillColor(red: 0.14, green: 0.10, blue: 0.28, alpha: 1.0)
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Rich deep indigo -> royal violet -> orchid radial/linear backdrop clipped to squircle
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let baseColors = [
        CGColor(colorSpace: colorSpace, components: [0.11, 0.09, 0.24, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.27, 0.14, 0.56, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.56, 0.20, 0.78, 1.0])!
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: bgRect.minX, y: bgRect.maxY),
            end: CGPoint(x: bgRect.maxX, y: bgRect.minY),
            options: []
        )
    }

    // Subtle aurora highlight bloom in top-right & bottom-left
    let glowColors1 = [
        CGColor(colorSpace: colorSpace, components: [0.30, 0.78, 1.00, 0.34])!,
        CGColor(colorSpace: colorSpace, components: [0.30, 0.78, 1.00, 0.0])!
    ] as CFArray
    if let radial1 = CGGradient(colorsSpace: colorSpace, colors: glowColors1, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            radial1,
            startCenter: CGPoint(x: bgRect.maxX - bgRect.width * 0.18, y: bgRect.maxY - bgRect.height * 0.16),
            startRadius: 0,
            endCenter: CGPoint(x: bgRect.maxX - bgRect.width * 0.18, y: bgRect.maxY - bgRect.height * 0.16),
            endRadius: bgRect.width * 0.58,
            options: []
        )
    }

    let glowColors2 = [
        CGColor(colorSpace: colorSpace, components: [1.00, 0.36, 0.72, 0.28])!,
        CGColor(colorSpace: colorSpace, components: [1.00, 0.36, 0.72, 0.0])!
    ] as CFArray
    if let radial2 = CGGradient(colorsSpace: colorSpace, colors: glowColors2, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            radial2,
            startCenter: CGPoint(x: bgRect.minX + bgRect.width * 0.22, y: bgRect.minY + bgRect.height * 0.18),
            startRadius: 0,
            endCenter: CGPoint(x: bgRect.minX + bgRect.width * 0.22, y: bgRect.minY + bgRect.height * 0.18),
            endRadius: bgRect.width * 0.52,
            options: []
        )
    }

    // 3. Top sleek system menu bar strip inside squircle
    let topBarH = bgRect.height * 0.165
    let topBarMarginX = bgRect.width * 0.115
    let topBarY = bgRect.maxY - bgRect.height * 0.145 - topBarH
    let topBarRect = CGRect(
        x: bgRect.minX + topBarMarginX,
        y: topBarY,
        width: bgRect.width - topBarMarginX * 2,
        height: topBarH
    )
    let topBarPath = CGPath(
        roundedRect: topBarRect,
        cornerWidth: topBarH * 0.48,
        cornerHeight: topBarH * 0.48,
        transform: nil
    )

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.01),
        blur: s * 0.025,
        color: CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.25])!
    )
    ctx.addPath(topBarPath)
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(topBarPath)
    ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.34)
    ctx.setLineWidth(max(0.8, s * 0.008))
    ctx.strokePath()

    // Left sleek bar indicator inside top menu bar
    let leftLineH = topBarH * 0.32
    let leftLineW = topBarRect.width * 0.22
    let leftLineRect = CGRect(
        x: topBarRect.minX + topBarH * 0.42,
        y: topBarRect.midY - leftLineH / 2.0,
        width: leftLineW,
        height: leftLineH
    )
    ctx.addPath(CGPath(roundedRect: leftLineRect, cornerWidth: leftLineH / 2, cornerHeight: leftLineH / 2, transform: nil))
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.55)
    ctx.fillPath()

    // Right active anchor dot (representing WLP MenuBar trigger icon) + two minimal dots
    let topDotD = topBarH * 0.44
    let topDotY = topBarRect.midY - topDotD / 2.0
    let rightStartX = topBarRect.maxX - topBarH * 0.42 - topDotD

    // Active cyan-white WLP trigger dot
    let triggerDotRect = CGRect(x: rightStartX - topDotD * 1.45, y: topDotY, width: topDotD, height: topDotD)
    ctx.setFillColor(red: 0.42, green: 0.92, blue: 1.0, alpha: 1.0)
    ctx.fillEllipse(in: triggerDotRect)

    // Rightmost system dot
    let sysDotRect = CGRect(x: rightStartX, y: topDotY, width: topDotD, height: topDotD)
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.85)
    ctx.fillEllipse(in: sysDotRect)

    // 4. Small floating pointer chevron cleanly centered between top bar and floating aggregation dock
    let chevronCenterX = bgRect.midX
    let chevronTopY = topBarRect.minY - bgRect.height * 0.082
    let chevronW = bgRect.width * 0.068
    let chevronH = bgRect.height * 0.032
    ctx.saveGState()
    ctx.setStrokeColor(red: 0.55, green: 0.94, blue: 1.0, alpha: 0.90)
    ctx.setLineWidth(max(1.2, s * 0.018))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: chevronCenterX - chevronW, y: chevronTopY + chevronH))
    ctx.addLine(to: CGPoint(x: chevronCenterX, y: chevronTopY))
    ctx.addLine(to: CGPoint(x: chevronCenterX + chevronW, y: chevronTopY + chevronH))
    ctx.strokePath()
    ctx.restoreGState()

    // 5. Elevated Floating Aggregation Pill (hero element!)
    let pillMarginX = bgRect.width * 0.115
    let pillH = bgRect.height * 0.34
    let pillY = bgRect.minY + bgRect.height * 0.19
    let pillRect = CGRect(
        x: bgRect.minX + pillMarginX,
        y: pillY,
        width: bgRect.width - pillMarginX * 2,
        height: pillH
    )
    let pillRadius = pillH * 0.34
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillRadius, cornerHeight: pillRadius, transform: nil)

    // Deep elevated shadow under floating aggregation pill
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.028),
        blur: s * 0.055,
        color: CGColor(colorSpace: colorSpace, components: [0.04, 0.02, 0.14, 0.55])!
    )
    ctx.addPath(pillPath)
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.94)
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle vertical frosted white-to-lavender gradient inside the floating pill
    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.clip()
    let pillColors = [
        CGColor(colorSpace: colorSpace, components: [1.00, 1.00, 1.00, 0.98])!,
        CGColor(colorSpace: colorSpace, components: [0.92, 0.93, 0.99, 0.95])!
    ] as CFArray
    if let pillGrad = CGGradient(colorsSpace: colorSpace, colors: pillColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            pillGrad,
            start: CGPoint(x: pillRect.midX, y: pillRect.maxY),
            end: CGPoint(x: pillRect.midX, y: pillRect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // Crisp luminous rim around floating pill
    ctx.addPath(pillPath)
    ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
    ctx.setLineWidth(max(1.0, s * 0.01))
    ctx.strokePath()

    // 6. Inside the floating pill: Bold geometric "W" monogram tile + 2 colorful aggregated icon badges
    let innerPadX = pillRect.width * 0.095
    let tileSize = pillH * 0.56
    let tileY = pillRect.midY - tileSize / 2.0
    let tileGap = (pillRect.width - innerPadX * 2 - tileSize * 3) / 2.0

    let tileSpecs: [(x: CGFloat, c1: [CGFloat], c2: [CGFloat], kind: Int)] = [
        (pillRect.minX + innerPadX, [0.36, 0.22, 0.92, 1.0], [0.64, 0.24, 0.96, 1.0], 0), // W monogram badge
        (pillRect.minX + innerPadX + tileSize + tileGap, [0.10, 0.72, 0.96, 1.0], [0.22, 0.44, 0.98, 1.0], 1), // Layers glyph
        (pillRect.minX + innerPadX + (tileSize + tileGap) * 2, [0.98, 0.42, 0.48, 1.0], [0.98, 0.66, 0.24, 1.0], 2) // Sparkle/Grid glyph
    ]

    for spec in tileSpecs {
        let tRect = CGRect(x: spec.x, y: tileY, width: tileSize, height: tileSize)
        let tRad = tileSize * 0.28
        let tPath = CGPath(roundedRect: tRect, cornerWidth: tRad, cornerHeight: tRad, transform: nil)

        ctx.saveGState()
        ctx.addPath(tPath)
        ctx.clip()
        let cols = [
            CGColor(colorSpace: colorSpace, components: spec.c1)!,
            CGColor(colorSpace: colorSpace, components: spec.c2)!
        ] as CFArray
        if let g = CGGradient(colorsSpace: colorSpace, colors: cols, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                g,
                start: CGPoint(x: tRect.minX, y: tRect.maxY),
                end: CGPoint(x: tRect.maxX, y: tRect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Crisp white vector glyph inside each tile
        ctx.saveGState()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.96)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.96)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let lw = max(1.2, tileSize * 0.115)
        ctx.setLineWidth(lw)

        if spec.kind == 0 {
            // Crisp geometric "W"
            let lx = tRect.minX + tileSize * 0.21
            let rx = tRect.maxX - tileSize * 0.21
            let topY = tRect.maxY - tileSize * 0.27
            let botY = tRect.minY + tileSize * 0.27
            let midY = tRect.midY + tileSize * 0.04
            let w = rx - lx
            ctx.move(to: CGPoint(x: lx, y: topY))
            ctx.addLine(to: CGPoint(x: lx + w * 0.24, y: botY))
            ctx.addLine(to: CGPoint(x: tRect.midX, y: midY))
            ctx.addLine(to: CGPoint(x: rx - w * 0.24, y: botY))
            ctx.addLine(to: CGPoint(x: rx, y: topY))
            ctx.strokePath()
        } else if spec.kind == 1 {
            // Crisp geometric "L" optically centered with matching cap height
            let lx = tRect.minX + tileSize * 0.34
            let rx = tRect.maxX - tileSize * 0.28
            let topY = tRect.maxY - tileSize * 0.27
            let botY = tRect.minY + tileSize * 0.27
            ctx.move(to: CGPoint(x: lx, y: topY))
            ctx.addLine(to: CGPoint(x: lx, y: botY))
            ctx.addLine(to: CGPoint(x: rx, y: botY))
            ctx.strokePath()
        } else {
            // Crisp geometric "P" optically centered with matching cap height & rounded bowl
            let lx = tRect.minX + tileSize * 0.33
            let topY = tRect.maxY - tileSize * 0.27
            let botY = tRect.minY + tileSize * 0.27
            let midY = tRect.midY - tileSize * 0.01
            let bowlRadius = (topY - midY) / 2.0
            let bowlCenterX = lx + tileSize * 0.22
            let bowlCenterY = midY + bowlRadius

            ctx.move(to: CGPoint(x: lx, y: botY))
            ctx.addLine(to: CGPoint(x: lx, y: topY))
            ctx.addLine(to: CGPoint(x: bowlCenterX, y: topY))
            ctx.addArc(
                center: CGPoint(x: bowlCenterX, y: bowlCenterY),
                radius: bowlRadius,
                startAngle: .pi / 2.0,
                endAngle: -.pi / 2.0,
                clockwise: true
            )
            ctx.addLine(to: CGPoint(x: lx, y: midY))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // 7. Outer subtle glass specular inner border on squircle
    ctx.addPath(bgPath)
    ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in entries {
    if let png = renderIconPNG(px: px) {
        try png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
