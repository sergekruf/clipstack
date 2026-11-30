import AppKit
import ClipCore
import ClipSystem
import Quartz

/// Файлы для системного предпросмотра Quick Look. Элементы, которые не являются файлами, пишутся во временную
/// папку: текст — .txt (или .rtf, если было форматирование), картинка — .png, цвет — образец .png.
enum QuickLookFiles {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClipStackPreview", isDirectory: true)

    /// Готовит файлы для строки (вне главного потока).
    static func urls(for row: ItemRow, store: Store) -> [URL] {
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let reps = try? store.representations(id: row.id) else { return [] }
        let base = safeName(row.displayText, fallback: "ClipStack-\(row.id)")
        switch row.kind {
        case .file:
            return reps.filter { $0.uti == UTI.fileURL }.compactMap { Classifier.filePath(from: $0.data) }
                .filter { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        case .image:
            guard let data = reps.first(where: { $0.uti == UTI.png })?.data
                    ?? reps.first(where: { UTI.imageTypes.contains($0.uti) }).flatMap({ ImageTools.pngData(from: $0.data) })
            else { return [] }
            return write(data, name: base, ext: "png")
        case .color:
            if let png = swatch(row.preview) { return write(png, name: base, ext: "png") }
            return writeText(reps, row: row, name: base)
        case .text, .link:
            if let rtf = reps.first(where: { $0.uti == UTI.rtf })?.data {
                return write(rtf, name: base, ext: "rtf")
            }
            return writeText(reps, row: row, name: base)
        }
    }

    private static func writeText(_ reps: [Representation], row: ItemRow, name: String) -> [URL] {
        let text = PasteboardWriter.plainText(from: reps) ?? row.preview
        return write(Data(text.utf8), name: name, ext: "txt")
    }

    private static func write(_ data: Data, name: String, ext: String) -> [URL] {
        let url = directory.appendingPathComponent(name).appendingPathExtension(ext)
        do {
            try data.write(to: url, options: .atomic)
            return [url]
        } catch {
            return []
        }
    }

    /// Имя файла из начала текста — его видно в заголовке Quick Look.
    private static func safeName(_ s: String, fallback: String) -> String {
        let cleaned = s.prefix(40).map { "/:\\\n\r\t".contains($0) ? " " : $0 }
        let name = String(cleaned).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? fallback : name
    }

    private static func swatch(_ value: String) -> Data? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep, let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        (ColorParser.color(value) ?? .clear).setFill()
        NSRect(x: 0, y: 0, width: 480, height: 320).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

/// Источник данных и делегат системной панели Quick Look.
@MainActor
final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var urls: [URL] = []
    /// ↑/↓ при открытом предпросмотре — соседний элемент списка.
    var onMove: ((Int) -> Void)?
    var onClose: (() -> Void)?

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let url: URL? = MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] : nil }
        return url.map { $0 as NSURL }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let code = event.keyCode
        return MainActor.assumeIsolated {
            switch code {
            case 126: onMove?(-1); return true   // ↑
            case 125: onMove?(1); return true    // ↓
            case 49: panel?.orderOut(nil); onClose?(); return true // пробел — закрыть
            default: return false
            }
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { onClose?() }
    }
}
