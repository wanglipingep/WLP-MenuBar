import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments.filter { $0 != "--" }
let outPath = args.count > 1 ? args[1] : "dmg_background.png"

// 600 x 380 pt at 2x Retina (1200 x 760 px, 144 DPI)
let widthPt: CGFloat = 600
let heightPt: CGFloat = 380
let scale: CGFloat = 2.0
let widthPx = Int(widthPt * scale)
let heightPx = Int(heightPt * scale)

let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: widthPx,
    height: heightPx,
    bitsPerComponent: 8,
    bytesPerRow: widthPx * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    exit(1)
}

ctx.scaleBy(x: scale, y: scale)

// Soft modern lavender-tinted light gradient matching WLP MenuBar's original royal-violet icon
let bgColors = [
    CGColor(colorSpace: colorSpace, components: [0.98, 0.97, 1.00, 1.0])!,
    CGColor(colorSpace: colorSpace, components: [0.93, 0.92, 0.98, 1.0])!
] as CFArray
if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: 0, y: heightPt),
        end: CGPoint(x: widthPt, y: 0),
        options: []
    )
}

// Subtle decorative rounded card slots for left (App) and right (Applications)
let leftSlot = CGRect(x: 92, y: 120, width: 146, height: 150)
let rightSlot = CGRect(x: 362, y: 120, width: 146, height: 150)
for slot in [leftSlot, rightSlot] {
    let path = CGPath(roundedRect: slot, cornerWidth: 20, cornerHeight: 20, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.70)
    ctx.fillPath()
    ctx.addPath(path)
    ctx.setStrokeColor(red: 0.42, green: 0.24, blue: 0.88, alpha: 0.16)
    ctx.setLineWidth(1.2)
    ctx.strokePath()
    ctx.restoreGState()
}

// Center drag arrow pointing from left app icon -> right Applications folder
let arrowY: CGFloat = 195
ctx.saveGState()
ctx.setStrokeColor(red: 0.45, green: 0.24, blue: 0.88, alpha: 0.86)
ctx.setLineWidth(3.5)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)

// Arrow shaft
ctx.move(to: CGPoint(x: 264, y: arrowY))
ctx.addLine(to: CGPoint(x: 332, y: arrowY))
ctx.strokePath()

// Arrow head
ctx.move(to: CGPoint(x: 320, y: arrowY + 11))
ctx.addLine(to: CGPoint(x: 334, y: arrowY))
ctx.addLine(to: CGPoint(x: 320, y: arrowY - 11))
ctx.strokePath()
ctx.restoreGState()

// Helper to draw centered text with CoreText
func drawCenteredText(_ text: String, y: CGFloat, fontSize: CGFloat, weight: CGFloat, color: CGColor) {
    let fontDescriptor = CTFontDescriptorCreateWithAttributes([
        kCTFontFamilyNameAttribute: "PingFang SC",
        kCTFontTraitsAttribute: [kCTFontWeightTrait: weight]
    ] as CFDictionary)
    let font = CTFontCreateWithFontDescriptor(fontDescriptor, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrStr)
    let bounds = CTLineGetBoundsWithOptions(line, [])
    let x = (widthPt - bounds.width) / 2.0
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

drawCenteredText(
    "安装 WLP MenuBar",
    y: heightPt - 54,
    fontSize: 20,
    weight: 0.3,
    color: CGColor(colorSpace: colorSpace, components: [0.12, 0.16, 0.24, 1.0])!
)

drawCenteredText(
    "请将左侧图标拖入右侧「应用程序」文件夹以完成安装",
    y: 44,
    fontSize: 13,
    weight: 0.0,
    color: CGColor(colorSpace: colorSpace, components: [0.38, 0.42, 0.50, 1.0])!
)

guard let cgImage = ctx.makeImage() else { exit(1) }
let url = URL(fileURLWithPath: outPath)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    exit(1)
}
let props: [CFString: Any] = [
    kCGImagePropertyDPIWidth: 144,
    kCGImagePropertyDPIHeight: 144
]
CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
guard CGImageDestinationFinalize(dest) else { exit(1) }
