import AppKit
import ClipCore

/// Запись в буфер обмена. Каждая запись помечается `local.clipstack.own`, чтобы монитор её пропустил.
public final class PasteboardWriter: @unchecked Sendable {
    public let pasteboard: NSPasteboard
    private let lock = NSLock()
    /// Провайдеры ленивых данных живут до следующей записи.
    private var providers: [NSObject] = []

    /// Дополнительные метки на каждую запись (замеры: Transient — чтобы другие менеджеры не сохраняли тестовые данные).
    public let extraMarkers: [String]

    public init(_ pasteboard: NSPasteboard = .general, extraMarkers: [String] = []) {
        self.pasteboard = pasteboard
        self.extraMarkers = extraMarkers
    }

    /// Пишет представления с сохранением элементов буфера (по `pbIndex`) и порядка типов.
    /// Возвращает `changeCount` после записи.
    @discardableResult
    public func write(_ reps: [Representation], plainTextOnly: Bool = false) -> Int {
        if plainTextOnly {
            let text = Self.plainText(from: reps)
            return writeText(text ?? "")
        }
        var groups: [(Int, [Representation])] = []
        for rep in reps {
            if let i = groups.firstIndex(where: { $0.0 == rep.pbIndex }) {
                groups[i].1.append(rep)
            } else {
                groups.append((rep.pbIndex, [rep]))
            }
        }
        var newProviders: [NSObject] = []
        let items: [NSPasteboardItem] = groups.map { _, group in
            let item = NSPasteboardItem()
            for rep in group {
                item.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.uti))
            }
            let types = Set(group.map(\.uti))
            if let png = group.first(where: { $0.uti == UTI.png })?.data, !types.contains(UTI.tiff) {
                let provider = LazyTIFFProvider(png: png)
                item.setDataProvider(provider, forTypes: [.tiff])
                newProviders.append(provider)
            }
            return item
        }
        return commit(items, providers: newProviders)
    }

    @discardableResult
    public func writeText(_ text: String) -> Int {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        return commit([item], providers: [])
    }

    /// Несколько файлов одной записью.
    @discardableResult
    public func writeFiles(_ urls: [URL]) -> Int {
        let items = urls.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        return commit(items, providers: [])
    }

    private func commit(_ items: [NSPasteboardItem], providers newProviders: [NSObject]) -> Int {
        let all = items.isEmpty ? [NSPasteboardItem()] : items
        all[0].setData(Data(), forType: NSPasteboard.PasteboardType(UTI.ownMarker))
        for m in extraMarkers { all[0].setData(Data(), forType: NSPasteboard.PasteboardType(m)) }
        lock.lock()
        defer { lock.unlock() }
        providers = newProviders
        pasteboard.clearContents()
        pasteboard.writeObjects(all)
        return pasteboard.changeCount
    }

    public static func plainText(from reps: [Representation]) -> String? {
        if let d = reps.first(where: { $0.uti == UTI.plainText })?.data, let s = String(data: d, encoding: .utf8) { return s }
        if let d = reps.first(where: { $0.uti == UTI.utf16Text })?.data, let s = String(data: d, encoding: .utf16) { return s }
        for uti in [UTI.rtf, UTI.rtfd, UTI.html] {
            if let d = reps.first(where: { $0.uti == uti })?.data, let s = RichText.extractor(d, uti) { return s }
        }
        let paths = reps.filter { $0.uti == UTI.fileURL }.compactMap { Classifier.filePath(from: $0.data) }
        if !paths.isEmpty { return paths.joined(separator: "\n") }
        if let d = reps.first(where: { $0.uti == UTI.url })?.data, let s = String(data: d, encoding: .utf8) { return s }
        return nil
    }
}

/// TIFF отдаётся лениво: кодируется из PNG, только если читатель его запросит.
final class LazyTIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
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
