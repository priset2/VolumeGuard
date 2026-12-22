import AppKit

// 用原生 AppKit 绘制 1024×1024 应用图标：深蓝底 + 扬声器/声波 + “40%” 限幅徽章。
// 用法：swift make_icon.swift <输出 PNG 路径>
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size: CGFloat = 1024

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)!
let ctx = NSGraphicsContext.current!.cgContext
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

// 圆角方形底板（macOS 图标留白）
let plate = NSRect(x: 56, y: 56, width: 912, height: 912)
let platePath = NSBezierPath(roundedRect: plate, xRadius: 220, yRadius: 220)
platePath.addClip()
let bg = NSGradient(colors: [color(0x0E2A52), color(0x0B6E7A)])!
bg.draw(in: platePath, angle: -62)
// 顶部柔光
let glow = NSGradient(colors: [NSColor.white.withAlphaComponent(0.16), NSColor.white.withAlphaComponent(0)])!
glow.draw(in: NSBezierPath(ovalIn: NSRect(x: -160, y: 560, width: 900, height: 620)), relativeCenterPosition: NSPoint(x: 0, y: 0))
// 边缘描边
NSColor.white.withAlphaComponent(0.14).setStroke()
platePath.lineWidth = 6
platePath.stroke()
NSGraphicsContext.current!.cgContext.resetClip()

// 扬声器主体
let speakerColor = NSColor.white
speakerColor.setFill()
NSBezierPath(roundedRect: NSRect(x: 286, y: 420, width: 136, height: 184), xRadius: 30, yRadius: 30).fill()
let cone = NSBezierPath()
cone.move(to: NSPoint(x: 408, y: 420))
cone.line(to: NSPoint(x: 568, y: 318))
cone.line(to: NSPoint(x: 568, y: 706))
cone.line(to: NSPoint(x: 408, y: 604))
cone.close()
cone.fill()

// 声波
func wave(radius: CGFloat, alpha: CGFloat, width: CGFloat) {
    let path = NSBezierPath()
    path.appendArc(withCenter: NSPoint(x: 574, y: 512), radius: radius, startAngle: -46, endAngle: 46, clockwise: false)
    path.lineWidth = width
    path.lineCapStyle = .round
    NSColor.white.withAlphaComponent(alpha).setStroke()
    path.stroke()
}
wave(radius: 126, alpha: 0.95, width: 46)
wave(radius: 222, alpha: 0.55, width: 46)

// 右下角 “40%” 限幅徽章
let badgeCenter = NSPoint(x: 712, y: 700)
let badgeRadius: CGFloat = 156
let badgeRect = NSRect(x: badgeCenter.x - badgeRadius, y: badgeCenter.y - badgeRadius,
                       width: badgeRadius * 2, height: badgeRadius * 2)
// 阴影
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 36, color: NSColor.black.withAlphaComponent(0.35).cgColor)
NSBezierPath(ovalIn: badgeRect).fill()
ctx.restoreGState()
let badgePath = NSBezierPath(ovalIn: badgeRect)
let badgeGradient = NSGradient(colors: [color(0xFFC24D), color(0xFF8A1F)])!
badgeGradient.draw(in: badgePath, angle: -90)
NSColor.white.withAlphaComponent(0.95).setStroke()
badgePath.lineWidth = 16
badgePath.stroke()

let fontDesc = NSFont.systemFont(ofSize: 122, weight: .heavy).fontDescriptor.withDesign(.rounded) ?? NSFont.systemFont(ofSize: 122, weight: .heavy).fontDescriptor
let font = NSFont(descriptor: fontDesc, size: 122) ?? NSFont.systemFont(ofSize: 122, weight: .heavy)
let text = NSAttributedString(string: "40%", attributes: [
    .font: font,
    .foregroundColor: color(0x10233F)
])
let textSize = text.size()
text.draw(at: NSPoint(x: badgeCenter.x - textSize.width / 2, y: badgeCenter.y - textSize.height / 2 + 2))

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("无法生成 PNG")
}
try png.write(to: URL(fileURLWithPath: outPath))
print("icon written: \(outPath)")