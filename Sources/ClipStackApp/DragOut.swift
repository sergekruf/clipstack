import AppKit
import ClipCore
import ClipSystem

/// Содержимое для перетаскивания элементов из панели в другие приложения.
/// Каждый элемент буфера — отдельный объект перетаскивания с исходными форматами: текстовое поле получает
/// тексты через перенос строки, Finder и мессенджеры — файлы. Картинка дополнительно кладётся временным
/// файлом .png: без файла её не примут Finder, Telegram и формы загрузки в браузере.
@MainActor
enum DragOut {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClipStackDrag", isDirectory: true)

    struct Content {
        var items: [NSPasteboardItem] = []
        /// Ленивые провайдеры TIFF должны жить, пока идёт перетаскивание.
        var providers: [NSObject] = []
    }

    static func content(for rows: [ItemRow], store: Store) -> Content {
        removeStaleFiles()
        var out = Content()
        let fm = FileManager.default
        for row in rows {
            guard let reps = try? store.representations(id: row.id), !reps.isEmpty else { continue }
            var groups: [(Int, [Representation])] = []
            for rep in reps {
                if let i = groups.firstIndex(where: { $0.0 == rep.pbIndex }) { groups[i].1.append(rep) } else { groups.append((rep.pbIndex, [rep])) }
            }
            for (index, group) in groups {
                let item = NSPasteboardItem()
                for rep in group {
                    // Ссылка на файл, которого уже нет (картинка из браузера), только помешает получателю.
                    if rep.uti == UTI.fileURL, let path = Classifier.filePath(from: rep.data), !fm.fileExists(atPath: path) { continue }
                    if rep.uti == UTI.ownMarker { continue }
                    item.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.uti))
                }
                let types = Set(group.map(\.uti))
                if row.kind == .image, index == groups.first?.0 {
                    let png = group.first(where: { $0.uti == UTI.png })?.data
                        ?? group.first(where: { UTI.imageTypes.contains($0.uti) }).flatMap { ImageTools.pngData(from: $0.data) }
                    if let png {
                        if !types.contains(UTI.png) { item.setData(png, forType: .png) }
                        if !types.contains(UTI.tiff) {
                            let provider = LazyTIFFImageProvider(png: png)
                            item.setDataProvider(provider, forTypes: [.tiff])
                            out.providers.append(provider)
                        }
                        let hasLiveFile = item.types.contains(.fileURL)
                        if !hasLiveFile, let url = writeTemp(png, name: QuickLookFiles.safeName(row.displayText, fallback: "ClipStack-\(row.id)"), ext: "png") {
                            item.setString(url.absoluteString, forType: .fileURL)
                        }
                    }
                }
                if !item.types.isEmpty { out.items.append(item) }
            }
        }
        return out
    }

    private static func writeTemp(_ data: Data, name: String, ext: String) -> URL? {
        let dir = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = dir.appendingPathComponent(name).appendingPathExtension(ext)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Временные файлы живут час: получатель может дочитывать файл уже после отпускания мыши.
    private static func removeStaleFiles() {
        let fm = FileManager.default
        let limit = Date().addingTimeInterval(-3600)
        guard let dirs = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for dir in dirs {
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if created < limit { try? fm.removeItem(at: dir) }
        }
    }
}

/// TIFF для старых получателей — кодируется из PNG, только если его запросят.
final class LazyTIFFImageProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    let png: Data

    init(png: Data) {
        self.png = png
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .tiff, let tiff = ImageTools.tiffData(from: png) {
            item.setData(tiff, forType: .tiff)
        }
    }
}
