// Писатель для замеров: кладёт в общий буфер N элементов с метками Transient + local.clipstack.selftest
// (другие менеджеры буфера их не сохраняют) и пишет журнал `write <ns> <changeCount> <token>`.
// В конце восстанавливает исходное содержимое буфера.
//   swiftc -O scripts/bench-writer.swift -o build/bench-writer
//   build/bench-writer <count> <intervalMs> <text|image> <token> <log>
import AppKit

let args = CommandLine.arguments
guard args.count >= 6, let count = Int(args[1]), let interval = Double(args[2]) else {
    print("usage: bench-writer <count> <intervalMs> <text|image> <token> <log>")
    exit(2)
}
let kind = args[3], token = args[4], logPath = args[5]
let pb = NSPasteboard.general
let saved = (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }

func make4K(_ seed: Int) -> Data? {
    let w = 3840, h = 2160
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(red: CGFloat(seed % 7) / 7, green: 0.4, blue: 0.7, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    for k in 0..<300 {
        ctx.setFillColor(CGColor(red: CGFloat((k * 37 + seed) % 255) / 255, green: CGFloat((k * 91) % 255) / 255, blue: 0.5, alpha: 0.7))
        ctx.fillEllipse(in: CGRect(x: (k * 197 + seed * 13) % w, y: (k * 113) % h, width: 140, height: 140))
    }
    guard let img = ctx.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
}

var log: [String] = []
let images = kind == "image" ? (0..<count).compactMap { make4K($0) } : []
for i in 0..<count {
    let item = NSPasteboardItem()
    let label = "\(token)-\(i)"
    if kind == "image", i < images.count {
        item.setData(images[i], forType: .png)
    } else {
        item.setString(label, forType: .string)
    }
    item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
    item.setData(Data(), forType: .init("local.clipstack.selftest"))
    let t = DispatchTime.now().uptimeNanoseconds
    pb.clearContents()
    pb.writeObjects([item])
    log.append("write \(t) \(pb.changeCount) \(label)")
    Thread.sleep(forTimeInterval: interval / 1000)
}
if !saved.isEmpty {
    pb.clearContents()
    pb.writeObjects(saved.map { pairs in let it = NSPasteboardItem(); for (t, d) in pairs { it.setData(d, forType: t) }; return it })
}
try? log.joined(separator: "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
