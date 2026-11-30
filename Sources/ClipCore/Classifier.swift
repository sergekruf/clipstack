import CryptoKit
import Foundation

public struct CaptureOptions: Sendable, Equatable {
    /// Представление больше этого размера пропускается.
    public var maxRepresentationBytes: Int
    public var textLimit: Int
    public var previewLimit: Int

    public init(maxRepresentationBytes: Int = 200 * 1024 * 1024, textLimit: Int = 100_000, previewLimit: Int = 300) {
        self.maxRepresentationBytes = maxRepresentationBytes
        self.textLimit = textLimit
        self.previewLimit = previewLimit
    }
}

/// Результат классификации снимка — всё, что нужно для записи в базу.
public struct ClassifiedCapture: Sendable {
    public var kind: ItemKind
    public var hash: Data
    public var text: String?
    public var preview: String
    public var hasRich: Bool
    public var byteSize: Int
    public var width: Int?
    public var height: Int?
    public var representations: [Representation]
    /// Основные байты картинки (для миниатюры).
    public var imageData: Data?
}

/// Чистая классификация снимка буфера: нормализация типов, вид, хеш, текст, превью.
public enum Classifier {
    /// Внешний конвертер форматированного текста в простой (RTF/HTML → строка). Подставляется из ClipSystem.
    public typealias RichTextExtractor = @Sendable (_ data: Data, _ uti: String) -> String?

    public static func isLegacyOrDynamic(_ uti: String) -> Bool {
        if uti.hasPrefix("dyn.") { return true }
        if uti.hasPrefix("CorePasteboardFlavorType") || uti.hasPrefix("NeXT ") || uti.hasPrefix("Apple ") { return true }
        if !uti.contains(".") { return true } // NSStringPboardType, NSFilenamesPboardType, …
        return false
    }

    public static func isMarker(_ uti: String) -> Bool {
        uti.hasPrefix("org.nspasteboard.") || uti.hasPrefix("local.clipstack.")
    }

    /// Оставляет только представления, которые стоит хранить (раздел 6 «Какие типы сохраняем»).
    public static func normalize(_ reps: [Representation], options: CaptureOptions = CaptureOptions()) -> [Representation] {
        var result = reps.filter { rep in
            !isLegacyOrDynamic(rep.uti) && !isMarker(rep.uti) && rep.data.count <= options.maxRepresentationBytes
        }
        let indices = Set(result.map(\.pbIndex))
        for index in indices {
            let typesHere = Set(result.filter { $0.pbIndex == index }.map(\.uti))
            if typesHere.contains(UTI.html) {
                result.removeAll { $0.pbIndex == index && $0.uti == UTI.webArchive }
            }
            if typesHere.contains(UTI.png) {
                result.removeAll { $0.pbIndex == index && $0.uti == UTI.tiff }
            } else if typesHere.contains(UTI.tiff),
                      let pos = result.firstIndex(where: { $0.pbIndex == index && $0.uti == UTI.tiff }) {
                if let png = ImageTools.pngData(from: result[pos].data) {
                    result[pos] = Representation(pbIndex: index, uti: UTI.png, data: png)
                }
            }
        }
        return result
    }

    public static func classify(_ snapshot: Snapshot,
                                options: CaptureOptions = CaptureOptions(),
                                richText: RichTextExtractor? = nil) -> ClassifiedCapture? {
        let reps = normalize(snapshot.representations, options: options)
        guard !reps.isEmpty else { return nil }
        let types = Set(reps.map(\.uti))
        let byteSize = reps.reduce(0) { $0 + $1.data.count }
        let hasRich = !types.isDisjoint(with: UTI.richTextTypes)

        let fileReps = reps.filter { $0.uti == UTI.fileURL }
        let imageRep = reps.first(where: { $0.uti == UTI.png }) ?? reps.first(where: { UTI.imageTypes.contains($0.uti) })

        // Браузеры кладут картинку вместе со ссылкой на временный файл: это картинка, а не файл.
        let browserImage: Bool = {
            guard imageRep != nil, fileReps.count == 1, let path = filePath(from: fileReps[0].data) else { return false }
            return isImagePath(path) || !FileManager.default.fileExists(atPath: path)
        }()

        // 1. Файлы
        if !fileReps.isEmpty, !browserImage {
            let paths = fileReps.compactMap { filePath(from: $0.data) }
            if !paths.isEmpty {
                let names = paths.map { ($0 as NSString).lastPathComponent }
                let joined = paths.joined(separator: "\n")
                return ClassifiedCapture(
                    kind: .file, hash: digest("f:", Data(joined.utf8)), text: clip(joined, options.textLimit),
                    preview: makePreview(names.joined(separator: ", "), limit: options.previewLimit),
                    hasRich: false, byteSize: byteSize, width: nil, height: nil, representations: reps, imageData: nil)
            }
        }

        // 2. Картинки
        if let imageRep {
            let size = ImageTools.pixelSize(imageRep.data)
            let label = size.map { "Картинка \($0.width)×\($0.height)" } ?? "Картинка"
            return ClassifiedCapture(
                kind: .image, hash: digest("i:", imageRep.data), text: nil, preview: label,
                hasRich: hasRich, byteSize: byteSize, width: size?.width, height: size?.height,
                representations: reps, imageData: imageRep.data)
        }

        // 3–5. Текст, ссылка, цвет
        if let text = extractText(reps, richText: richText) {
            let kind = textKind(text)
            let preview = makePreview(text, limit: options.previewLimit)
            return ClassifiedCapture(
                kind: kind, hash: digest("t:", Data(text.utf8)), text: clip(text, options.textLimit),
                preview: preview.isEmpty ? "(пробелы)" : preview,
                hasRich: hasRich, byteSize: byteSize, width: nil, height: nil, representations: reps, imageData: nil)
        }

        // Неизвестные данные приложения — всё равно сохраняем, чтобы не терять копирование.
        var all = Data()
        for rep in reps.sorted(by: { ($0.pbIndex, $0.uti) < ($1.pbIndex, $1.uti) }) {
            all.append(Data(rep.uti.utf8))
            all.append(rep.data)
        }
        let label = reps.first.map { "Данные (\($0.uti))" } ?? "Данные"
        return ClassifiedCapture(
            kind: .text, hash: digest("d:", all), text: nil, preview: makePreview(label, limit: options.previewLimit),
            hasRich: hasRich, byteSize: byteSize, width: nil, height: nil, representations: reps, imageData: nil)
    }

    // MARK: - Помощники

    static func extractText(_ reps: [Representation], richText: RichTextExtractor?) -> String? {
        if let d = reps.first(where: { $0.uti == UTI.plainText })?.data, let s = String(data: d, encoding: .utf8) {
            return s
        }
        if let d = reps.first(where: { $0.uti == UTI.utf16Text })?.data, let s = String(data: d, encoding: .utf16) {
            return s
        }
        if let richText {
            for uti in [UTI.rtf, UTI.rtfd, UTI.html] {
                if let d = reps.first(where: { $0.uti == uti })?.data, let s = richText(d, uti), !s.isEmpty {
                    return s
                }
            }
        }
        if let d = reps.first(where: { $0.uti == UTI.url })?.data, let s = String(data: d, encoding: .utf8) {
            return s
        }
        return nil
    }

    public static func textKind(_ text: String) -> ItemKind {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isColor(t) { return .color }
        if isSingleURL(t) { return .link }
        return .text
    }

    public static func isSingleURL(_ t: String) -> Bool {
        guard !t.isEmpty, t.count < 4096, t.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: t), let scheme = url.scheme?.lowercased()
        else { return false }
        switch scheme {
        case "http", "https", "ftp", "sftp":
            return (url.host?.isEmpty == false)
        case "mailto", "tel", "ssh", "file":
            return t.count > scheme.count + 1
        default:
            return false
        }
    }

    public static func isColor(_ t: String) -> Bool {
        let s = t.lowercased()
        if s.hasPrefix("#") {
            let hex = s.dropFirst()
            return (hex.count == 3 || hex.count == 6) && hex.allSatisfy(\.isHexDigit)
        }
        for prefix in ["rgb(", "rgba("] where s.hasPrefix(prefix) && s.hasSuffix(")") {
            let inner = s.dropFirst(prefix.count).dropLast()
            let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let expected = prefix == "rgb(" ? 3 : 4
            guard parts.count == expected else { return false }
            for (i, part) in parts.enumerated() {
                if i < 3 {
                    guard let v = Int(part), (0...255).contains(v) else { return false }
                } else {
                    guard let a = Double(part), (0...1).contains(a) else { return false }
                }
            }
            return true
        }
        return false
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "webp", "bmp", "avif"]

    public static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    public static func filePath(from data: Data) -> String? {
        guard let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters.union(.whitespaces)),
              let url = URL(string: s), url.isFileURL
        else { return nil }
        return url.path(percentEncoded: false)
    }

    /// Превью: одна строка, пробельные серии схлопнуты, не длиннее `limit` символов.
    public static func makePreview(_ text: String, limit: Int) -> String {
        var out = ""
        out.reserveCapacity(min(limit, 512))
        var pendingSpace = false
        var count = 0
        // Смотрим только начало: превью не требует обхода 100 000 символов.
        for ch in text.prefix(limit * 4) {
            if ch.isWhitespace || ch.isNewline {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                count += 1
                pendingSpace = false
                if count >= limit { break }
            }
            out.append(ch)
            count += 1
            if count >= limit { break }
        }
        return out
    }

    static func clip(_ s: String, _ limit: Int) -> String {
        s.count > limit ? String(s.prefix(limit)) : s
    }

    public static func digest(_ tag: String, _ data: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(tag.utf8))
        hasher.update(data: data)
        return Data(hasher.finalize())
    }
}
