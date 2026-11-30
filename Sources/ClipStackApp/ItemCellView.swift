import AppKit
import ClipCore

/// Строка списка — один вид, который сам рисует иконку, номер, текст и подписи (без подвидов):
/// при смене выдачи перенастраивается одно свойство и перерисовывается один слой.
final class ItemCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ItemCell")
    static let textHeight: CGFloat = 44
    static let regularFont = NSFont.systemFont(ofSize: 13)
    static let boldFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let imageHeight: CGFloat = 72
    static let subtitleFont = NSFont.systemFont(ofSize: 11)
    static let shortcutFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
    static let badgeFont = NSFont.systemFont(ofSize: 11, weight: .bold)

    private(set) var rowID: Int64 = 0
    private var isImageRow = false
    private var titleText = ""
    private var titleBold = false
    private var subtitleText = ""
    private var shortcutText = ""
    private var number: Int?
    private var iconImage: NSImage?
    private var iconIsTemplate = true
    private var swatchColor: NSColor?
    /// Ключ уже показанной миниатюры: при перенастройке той же строки картинка не сбрасывается на заглушку.
    private var loadedKey: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { false }

    func configure(row: ItemRow, number: Int?, appName: String?, position: Int, thumbURL: URL?, filePath: String?) {
        rowID = row.id
        isImageRow = row.kind == .image
        titleText = row.displayText
        titleBold = row.title?.isEmpty == false
        var sub: [String] = []
        if row.isPinned { sub.append("📌") }
        if row.title?.isEmpty == false { sub.append(row.preview) }
        if let appName { sub.append(appName) }
        sub.append(Self.relative(row.sortAt))
        subtitleText = sub.joined(separator: " · ")
        shortcutText = position < 9 ? "⌘\(position + 1)" : ""
        self.number = number
        swatchColor = nil
        iconIsTemplate = true
        switch row.kind {
        case .image:
            showImage(key: "thumb:" + row.hashHex, placeholder: "photo", id: row.id) { done in
                guard let thumbURL else { return }
                ImageCache.shared.thumbnail(url: thumbURL, key: row.hashHex, completion: done)
            }
        case .file:
            if let path = filePath {
                showImage(key: "file:28:" + path, placeholder: "doc", id: row.id) { done in
                    ImageCache.shared.fileThumbnail(path: path, size: 28, completion: done)
                }
            } else {
                loadedKey = nil
                iconImage = Symbols.image("doc")
            }
        case .link:
            loadedKey = nil
            iconImage = Symbols.image("link")
        case .color:
            loadedKey = nil
            iconImage = nil
            swatchColor = ColorParser.color(row.preview)
        case .text:
            loadedKey = nil
            iconImage = Symbols.image("text.alignleft")
        }
        needsDisplay = true
    }

    /// Миниатюра из кэша или асинхронная загрузка. Уже показанная картинка остаётся на месте до замены.
    private func showImage(key: String, placeholder: String, id: Int64,
                           load: (@escaping (NSImage?) -> Void) -> Void) {
        if loadedKey == key, iconImage != nil {
            iconIsTemplate = false
            return
        }
        if let img = ImageCache.shared.cached(key) {
            iconImage = img
            iconIsTemplate = false
            loadedKey = key
            return
        }
        loadedKey = nil
        iconImage = Symbols.image(placeholder)
        iconIsTemplate = true
        load { [weak self] img in
            guard let self, self.rowID == id, let img else { return }
            self.iconImage = img
            self.iconIsTemplate = false
            self.loadedKey = key
            self.needsDisplay = true
        }
    }

    func setNumber(_ n: Int?) {
        guard n != number else { return }
        number = n
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let h = bounds.height
        let w = bounds.width
        // Номер отметки
        if let number {
            let r = NSRect(x: 8, y: (h - 20) / 2, width: 20, height: 20)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: r).fill()
            let s = NSAttributedString(string: "\(number)", attributes: [.font: Self.badgeFont, .foregroundColor: NSColor.white])
            let size = s.size()
            s.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
        }
        // Иконка, миниатюра или цвет
        let iconSize = isImageRow ? NSSize(width: 64, height: 56) : NSSize(width: 24, height: 24)
        let iconRect = NSRect(x: 34, y: (h - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
        if let swatchColor {
            let r = NSRect(x: 34, y: (h - 24) / 2, width: 24, height: 24)
            let p = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            swatchColor.setFill()
            p.fill()
            NSColor.separatorColor.setStroke()
            p.stroke()
        } else if let img = iconImage {
            let fit = Self.aspectFit(img.size, in: iconRect)
            if iconIsTemplate {
                Self.tinted(img, NSColor.secondaryLabelColor).draw(in: fit)
            } else {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: fit, xRadius: 4, yRadius: 4).addClip()
                img.draw(in: fit)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let textX = iconRect.maxX + 10
        let textW = max(40, w - textX - 40)
        let titleStyle = Self.truncating
        NSAttributedString(string: titleText, attributes: [
            .font: titleBold ? Self.boldFont : Self.regularFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: titleStyle,
        ]).draw(with: NSRect(x: textX, y: h / 2 - 1, width: textW, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        NSAttributedString(string: subtitleText, attributes: [
            .font: Self.subtitleFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: titleStyle,
        ]).draw(with: NSRect(x: textX, y: h / 2 - 17, width: textW, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if !shortcutText.isEmpty {
            NSAttributedString(string: shortcutText, attributes: [.font: Self.shortcutFont, .foregroundColor: NSColor.tertiaryLabelColor])
                .draw(at: NSPoint(x: w - 30, y: (h - 13) / 2))
        }
    }

    static let truncating: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    static func aspectFit(_ size: NSSize, in rect: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else { return rect }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return NSRect(x: rect.minX + (rect.width - w) / 2, y: rect.minY + (rect.height - h) / 2, width: w, height: h)
    }

    @MainActor static var tintCache: [ObjectIdentifier: NSImage] = [:]

    @MainActor static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        let key = ObjectIdentifier(image)
        if let t = tintCache[key] { return t }
        let t = NSImage(size: image.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tintCache[key] = t
        return t
    }

    static func relative(_ ts: Double) -> String {
        let d = Date().timeIntervalSince1970 - ts
        if d < 60 { return "только что" }
        if d < 3600 { return "\(Int(d / 60)) мин назад" }
        if d < 86_400 { return "\(Int(d / 3600)) ч назад" }
        if d < 7 * 86_400 { return "\(Int(d / 86_400)) дн назад" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: ts))
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM yyyy"
        return f
    }()
}

/// Растеризованные символы — один экземпляр на всё приложение.
@MainActor
enum Symbols {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String) -> NSImage? {
        if let img = cache[name] { return img }
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        cache[name] = img
        return img
    }
}

/// Подсветка курсора и отмеченных строк.
final class ItemRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("ItemRow")

    var isMarked = false { didSet { if oldValue != isMarked { needsDisplay = true } } }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isMarked else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(isMarked ? 0.32 : 0.22).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    /// Подсветка светлая — текст в строке остаётся обычного цвета.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

enum ColorParser {
    static func color(_ s: String) -> NSColor? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("#") {
            var hex = String(t.dropFirst())
            if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
            guard hex.count == 6, let v = Int(hex, radix: 16) else { return nil }
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                           blue: CGFloat(v & 0xff) / 255, alpha: 1)
        }
        if t.hasPrefix("rgb") {
            let inner = t.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }
            let parts = inner.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
            guard parts.count >= 3 else { return nil }
            return NSColor(srgbRed: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255,
                           alpha: parts.count > 3 ? parts[3] : 1)
        }
        return nil
    }
}

/// Пути файлов для миниатюр (заполняется при чтении деталей).
@MainActor
final class FilePathCache {
    static let shared = FilePathCache()
    private var paths: [Int64: String] = [:]
    func path(for id: Int64) -> String? { paths[id] }
    func set(_ path: String, for id: Int64) { paths[id] = path }
}
