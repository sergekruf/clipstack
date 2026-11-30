import AppKit
import ClipCore

/// Преобразование форматированного текста в простой — для поиска, когда приложение не положило plain text.
public enum RichText {
    public static let extractor: Classifier.RichTextExtractor = { data, uti in
        switch uti {
        case UTI.rtf:
            return NSAttributedString(rtf: data, documentAttributes: nil)?.string
        case UTI.rtfd:
            return NSAttributedString(rtfd: data, documentAttributes: nil)?.string
        case UTI.html:
            // Импорт HTML через NSAttributedString требует главного потока (WebKit) — снимаем теги сами.
            return String(data: data, encoding: .utf8).map(stripHTML)
        default:
            return nil
        }
    }

    public static func stripHTML(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count / 2)
        var inTag = false
        var tagName = ""
        var skipping = false
        for ch in html {
            if ch == "<" { inTag = true; tagName = ""; continue }
            if inTag {
                if ch == ">" {
                    inTag = false
                    let name = tagName.lowercased()
                    if name.hasPrefix("script") || name.hasPrefix("style") { skipping = true }
                    if name.hasPrefix("/script") || name.hasPrefix("/style") { skipping = false }
                    if ["br", "br/", "p", "/p", "div", "/div", "li", "tr", "/tr"].contains(where: { name.hasPrefix($0) }) {
                        out.append("\n")
                    }
                } else {
                    tagName.append(ch)
                }
                continue
            }
            if !skipping { out.append(ch) }
        }
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (k, v) in entities { out = out.replacingOccurrences(of: k, with: v) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
