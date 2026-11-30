import AppKit
import ClipCore
import ClipSystem

/// Правая часть панели: текст целиком, картинка, список файлов, цвет или порядок отмеченных.
@MainActor
final class PreviewView: NSView {
    private let textScroll = NSScrollView()
    private let textView = NSTextView()
    private let imageView = NSImageView()
    private let marksScroll = NSScrollView()
    private let marksStack = NSStackView()
    private let placeholder = NSTextField(labelWithString: "Нет элементов")
    private let swatch = NSView()
    private var token = 0

    var onUnmark: ((Int64) -> Void)?
    /// Детали показанного элемента (для строки состояния).
    var onDetail: ((ItemDetail?) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.drawsBackground = false
        textScroll.autohidesScrollers = true

        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter

        marksStack.orientation = .vertical
        marksStack.alignment = .leading
        marksStack.spacing = 6
        marksStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let flipped = FlippedView()
        flipped.addSubview(marksStack)
        marksStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            marksStack.topAnchor.constraint(equalTo: flipped.topAnchor),
            marksStack.leadingAnchor.constraint(equalTo: flipped.leadingAnchor),
            marksStack.trailingAnchor.constraint(equalTo: flipped.trailingAnchor),
            marksStack.bottomAnchor.constraint(lessThanOrEqualTo: flipped.bottomAnchor),
        ])
        marksScroll.documentView = flipped
        marksScroll.drawsBackground = false
        marksScroll.hasVerticalScroller = true
        marksScroll.autohidesScrollers = true

        placeholder.textColor = .tertiaryLabelColor
        placeholder.alignment = .center
        placeholder.font = .systemFont(ofSize: 15)

        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 16
        swatch.layer?.borderWidth = 1
        swatch.layer?.borderColor = NSColor.separatorColor.cgColor

        for v in [textScroll, imageView, marksScroll, placeholder, swatch] {
            v.isHidden = true
            addSubview(v)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        textScroll.frame = bounds
        marksScroll.frame = bounds
        imageView.frame = bounds.insetBy(dx: 16, dy: 16)
        placeholder.frame = NSRect(x: 0, y: bounds.midY - 12, width: bounds.width, height: 24)
        swatch.frame = NSRect(x: bounds.midX - 80, y: bounds.midY - 40, width: 160, height: 120)
        if let doc = marksScroll.documentView {
            doc.frame = NSRect(x: 0, y: 0, width: marksScroll.contentSize.width, height: max(marksScroll.contentSize.height, marksStack.fittingSize.height))
        }
    }

    private func showOnly(_ v: NSView?) {
        for s in [textScroll, imageView, marksScroll, placeholder, swatch] { s.isHidden = s !== v }
    }

    func showEmpty(_ message: String = "Нет элементов") {
        token += 1
        placeholder.stringValue = message
        showOnly(placeholder)
        onDetail?(nil)
    }

    func showItem(_ row: ItemRow, store: Store) {
        token += 1
        let t = token
        let id = row.id
        if row.kind == .image {
            imageView.image = nil
            if store.blobs.hasThumb(row.hashHex), let thumb = ImageCache.shared.cached("thumb:" + row.hashHex) {
                imageView.image = thumb
            }
            showOnly(imageView)
            let maxPixel = Int(max(bounds.width, bounds.height) * (window?.backingScaleFactor ?? 2))
            ImageCache.shared.preview(data: {
                (try? store.representations(id: id))?.first { UTI.imageTypes.contains($0.uti) }?.data
            }, key: row.hashHex, maxPixel: max(maxPixel, 256)) { [weak self] img in
                guard let self, self.token == t, let img else { return }
                self.imageView.image = img
            }
        }
        Task.detached(priority: .userInitiated) {
            let detail = try? store.detail(id: id)
            await MainActor.run { [weak self] in
                guard let self, self.token == t else { return }
                self.onDetail?(detail)
                guard let detail else { return }
                switch row.kind {
                case .image:
                    break
                case .color:
                    self.swatch.layer?.backgroundColor = ColorParser.color(detail.text ?? row.preview)?.cgColor
                    self.showOnly(self.swatch)
                case .file:
                    self.setText(detail.text ?? row.preview)
                default:
                    self.setText(detail.text ?? row.preview)
                }
            }
        }
    }

    private func setText(_ s: String) {
        // Огромные тексты показываем началом — превью не должно тормозить.
        let start = Metrics.now()
        let shown = s.utf16.count > 20_000 ? String(s.prefix(20_000)) + "\n…" : s
        textView.string = shown
        textView.scroll(.zero)
        showOnly(textScroll)
        Metrics.shared.record("preview.text", Metrics.ms(since: start))
    }

    func showMarks(_ rows: [ItemRow], appName: (ItemRow) -> String?) {
        token += 1
        for v in marksStack.arrangedSubviews { v.removeFromSuperview() }
        let header = NSTextField(labelWithString: "Порядок вставки (\(rows.count))")
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        marksStack.addArrangedSubview(header)
        for (i, row) in rows.enumerated() {
            let number = NSTextField(labelWithString: "\(i + 1)")
            number.font = .systemFont(ofSize: 11, weight: .bold)
            number.textColor = .white
            number.alignment = .center
            number.wantsLayer = true
            number.layer?.cornerRadius = 9
            number.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            number.widthAnchor.constraint(equalToConstant: 18).isActive = true
            number.heightAnchor.constraint(equalToConstant: 18).isActive = true
            let label = NSTextField(labelWithString: row.displayText)
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = appName(row)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let remove = NSButton(title: "✕", target: self, action: #selector(unmarkClicked(_:)))
            remove.bezelStyle = .inline
            remove.tag = Int(row.id)
            remove.refusesFirstResponder = true
            let line = NSStackView(views: [number, label, remove])
            line.spacing = 8
            marksStack.addArrangedSubview(line)
            line.widthAnchor.constraint(lessThanOrEqualToConstant: max(200, bounds.width - 24)).isActive = true
        }
        showOnly(marksScroll)
        needsLayout = true
        onDetail?(nil)
    }

    @objc private func unmarkClicked(_ sender: NSButton) {
        onUnmark?(Int64(sender.tag))
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
