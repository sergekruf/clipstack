// Рисует Resources/AppIcon.icns: swift scripts/make-icon.swift
import AppKit

let sizes: [(Int, String)] = [
    (16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"),
    (128, "128x128"), (256, "128x128@2x"), (256, "256x256"), (512, "256x256@2x"),
    (512, "512x512"), (1024, "512x512@2x"),
]
let out = URL(fileURLWithPath: "build/AppIcon.iconset")
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data? {
    let s = CGFloat(px)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.22, yRadius: rect.width * 0.22)
    NSGradient(starting: NSColor(calibratedRed: 0.27, green: 0.45, blue: 0.98, alpha: 1),
               ending: NSColor(calibratedRed: 0.52, green: 0.30, blue: 0.95, alpha: 1))?.draw(in: path, angle: -90)
    // Стопка карточек — центр всей стопки совпадает с центром плашки по обеим осям.
    let w = rect.width * 0.56, h = rect.height * 0.16
    let stepY = h * 0.95, stepX = s * 0.025
    let startY = rect.midY - (h + 2 * stepY) / 2
    for i in 0..<3 {
        let k = CGFloat(i)
        let r = NSRect(x: rect.midX - w / 2 + (k - 1) * stepX, y: startY + k * stepY, width: w, height: h)
        NSColor(white: 1, alpha: 0.55 + 0.15 * k).setFill()
        NSBezierPath(roundedRect: r, xRadius: h * 0.25, yRadius: h * 0.25).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (px, name) in sizes {
    guard let data = render(px) else { continue }
    try data.write(to: out.appendingPathComponent("icon_\(name).png"))
}
print("ok")
