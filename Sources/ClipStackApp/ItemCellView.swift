import AppKit
import ClipCore

/// Строка списка — чистый AppKit, раскладка фреймами, без Auto Layout.
final class ItemCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ItemCell")
    static let textHeight: CGFloat = 44
    static let imageHeight: CGFloat = 72

    private let badge = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")
    private let swatch = NSView()
    private(set) var rowID: Int64 = 0
    private var isImageRow = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        badge.alignment = .center
        badge.font = .systemFont(ofSize: 11, weight: .bold)
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 10
        badge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        badge.isHidden = true

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 4
        icon.layer?.masksToBounds = true

        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 6
        swatch.layer?.borderWidth = 1
        swatch.layer?.borderColor = NSColor.separatorColor.cgColor
        swatch.isHidden = true

        title.font = .systemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.truncatesLastVisibleLine = true

        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail

        shortcut.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        shortcut.textColor = .tertiaryLabelColor
        shortcut.alignment = .right

        for v in [badge, icon, swatch, title, subtitle, shortcut] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(row: ItemRow, number: Int?, appName: String?, position: Int, thumbURL: URL?, filePath: String?) {
        rowID = row.id
        isImageRow = row.kind == .image
        title.stringValue = row.displayText
        title.font = row.title?.isEmpty == false ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
        var sub: [String] = []
        if row.isPinned { sub.append("📌") }
        if row.title?.isEmpty == false { sub.append(row.preview) }
        if let appName { sub.append(appName) }
        sub.append(Self.relative(row.sortAt))
        subtitle.stringValue = sub.joined(separator: " · ")
        shortcut.stringValue = position < 9 ? "⌘\(position + 1)" : ""
        if let number {
            badge.isHidden = false
            badge.stringValue = "\(number)"
        } else {
            badge.isHidden = true
        }

        swatch.isHidden = true
        icon.isHidden = false
        icon.image = nil
        switch row.kind {
        case .image:
            icon.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            if let thumbURL {
                let id = row.id
                ImageCache.shared.thumbnail(url: thumbURL, key: row.hashHex) { [weak self] img in
                    guard let self, self.rowID == id, let img else { return }
                    self.icon.image = img
                }
            }
        case .file:
            icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
            if let path = filePath {
                let id = row.id
                ImageCache.shared.fileThumbnail(path: path, size: 28) { [weak self] img in
                    guard let self, self.rowID == id, let img else { return }
                    self.icon.image = img
                }
            }
        case .link:
            icon.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        case .color:
            icon.isHidden = true
            swatch.isHidden = false
            swatch.layer?.backgroundColor = ColorParser.color(row.preview)?.cgColor ?? NSColor.clear.cgColor
        case .text:
            icon.image = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil)
        }
        icon.contentTintColor = .secondaryLabelColor
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let w = bounds.width
        badge.frame = NSRect(x: 8, y: (h - 20) / 2, width: 20, height: 20)
        let iconSize: NSSize = isImageRow ? NSSize(width: 64, height: 56) : NSSize(width: 24, height: 24)
        let iconRect = NSRect(x: 34, y: (h - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
        icon.frame = iconRect
        swatch.frame = NSRect(x: 34, y: (h - 24) / 2, width: 24, height: 24)
        let textX = iconRect.maxX + 10
        shortcut.frame = NSRect(x: w - 34, y: (h - 14) / 2, width: 26, height: 14)
        let textW = max(40, w - textX - 40)
        title.frame = NSRect(x: textX, y: h / 2 - 1, width: textW, height: 18)
        subtitle.frame = NSRect(x: textX, y: h / 2 - 17, width: textW, height: 15)
    }

    static func relative(_ ts: Double) -> String {
        let d = Date().timeIntervalSince1970 - ts
        if d < 60 { return "только что" }
        if d < 3600 { return "\(Int(d / 60)) мин назад" }
        if d < 86_400 { return "\(Int(d / 3600)) ч назад" }
        if d < 7 * 86_400 { return "\(Int(d / 86_400)) дн назад" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM yyyy"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }
}

/// Подсветка курсора и отмеченных строк.
final class ItemRowView: NSTableRowView {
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
