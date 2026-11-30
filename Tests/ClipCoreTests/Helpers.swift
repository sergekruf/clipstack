import CoreGraphics
import Foundation
@testable import ClipCore

func tempDir(_ name: String = #function) -> URL {
    let safe = name.filter { $0.isLetter || $0.isNumber }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("clipstack-tests", isDirectory: true)
        .appendingPathComponent("\(safe)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func textSnapshot(_ s: String, source: SourceApp? = nil, extra: [Representation] = []) -> Snapshot {
    Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.plainText, data: Data(s.utf8))] + extra,
             changeCount: 1, source: source, date: Date())
}

func capture(_ s: String) throws -> ClassifiedCapture {
    guard let c = Classifier.classify(textSnapshot(s)) else { throw TestError.classify }
    return c
}

enum TestError: Error { case classify, missing }

/// Однопиксельная (или заданного размера) PNG-картинка.
func makePNG(width: Int = 4, height: Int = 4, seed: UInt8 = 0) -> Data {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<(width * height) {
        pixels[i * 4] = UInt8(truncatingIfNeeded: i &+ Int(seed))
        pixels[i * 4 + 1] = seed
        pixels[i * 4 + 2] = UInt8(truncatingIfNeeded: i / max(1, width))
        pixels[i * 4 + 3] = 255
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let png = ImageTools.encode(image, type: .png)
    else { return Data() }
    return png
}

func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    return s.isEmpty ? 0 : s[s.count / 2]
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
    let s = xs.sorted()
    guard !s.isEmpty else { return 0 }
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

func ms(_ d: Duration) -> Double {
    Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}

func measureMs(_ body: () throws -> Void) rethrows -> Double {
    let clock = ContinuousClock()
    let start = clock.now
    try body()
    return ms(clock.now - start)
}
