import AppKit
import ClipCore
import ImageIO
import QuickLookThumbnailing

/// Асинхронная загрузка миниатюр, иконок файлов и приложений через `NSCache`.
/// Декодирование — вне главного потока (`kCGImageSourceShouldCacheImmediately`).
@MainActor
final class ImageCache {
    static let shared = ImageCache()

    private let cache = NSCache<NSString, NSImage>()
    private var pending: [String: [(NSImage?) -> Void]] = [:]
    private let queue = DispatchQueue(label: "local.clipstack.images", qos: .userInitiated, attributes: .concurrent)

    init() {
        cache.countLimit = 400
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    /// Простой: превью и миниатюры загрузятся заново при следующем открытии.
    func trim() {
        cache.removeAllObjects()
    }

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    private func load(_ key: String, completion: @escaping (NSImage?) -> Void,
                      work: @escaping @Sendable () -> CGImage?) {
        if let img = cached(key) { completion(img); return }
        if pending[key] != nil { pending[key]?.append(completion); return }
        pending[key] = [completion]
        queue.async {
            let cg = work()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let image = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    if let image, let cg {
                        self.cache.setObject(image, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
                    }
                    let waiters = self.pending.removeValue(forKey: key) ?? []
                    for w in waiters { w(image) }
                }
            }
        }
    }

    /// Миниатюра картинки из `thumbs/<hash>.heic`, уменьшенная под строку списка (64×56 pt на Retina):
    /// ~60 КБ вместо ~1 МБ у файла 640 px, поэтому кэш не вытесняет миниатюры видимых строк.
    func thumbnail(url: URL, key: String, completion: @escaping (NSImage?) -> Void) {
        let maxPixel = Int(64 * (NSScreen.main?.backingScaleFactor ?? 2))
        load("thumb:" + key, completion: completion) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
    }

    /// Полноразмерная картинка для превью (уменьшенная до maxPixel).
    func preview(data: @escaping @Sendable () -> Data?, key: String, maxPixel: Int, completion: @escaping (NSImage?) -> Void) {
        load("preview:\(maxPixel):" + key, completion: completion) {
            guard let d = data(), let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
    }

    /// Миниатюра файла через QuickLook, лениво при первом показе.
    func fileThumbnail(path: String, size: CGFloat, completion: @escaping (NSImage?) -> Void) {
        let key = "file:\(Int(size)):" + path
        if let img = cached(key) { completion(img); return }
        if pending[key] != nil { pending[key]?.append(completion); return }
        pending[key] = [completion]
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: size, height: size),
                                                   scale: scale, representationTypes: .all)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
            let cg = rep?.cgImage
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    var image = cg.map { NSImage(cgImage: $0, size: NSSize(width: size, height: size)) }
                    if image == nil, FileManager.default.fileExists(atPath: path) {
                        image = NSWorkspace.shared.icon(forFile: path)
                    }
                    if let image { self.cache.setObject(image, forKey: key as NSString) }
                    let waiters = self.pending.removeValue(forKey: key) ?? []
                    for w in waiters { w(image) }
                }
            }
        }
    }

    func appIcon(bundleID: String) -> NSImage? {
        let key = "app:" + bundleID
        if let img = cached(key) { return img }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        cache.setObject(icon, forKey: key as NSString)
        return icon
    }
}
