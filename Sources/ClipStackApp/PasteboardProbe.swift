import AppKit
import Foundation

/// Диагностика доступа к буферу (раздел 15.1 спецификации). Содержимое буфера не пишется — только
/// метаданные: значение accessBehavior, число типов, длина данных и время вызовов.
enum PasteboardProbe {
    static func run() {
        let pb = NSPasteboard.general
        var lines: [String] = []
        func log(_ s: String) {
            lines.append(s)
            print(s)
        }
        func behavior() -> String {
            switch pb.accessBehavior {
            case .default: "default"
            case .ask: "ask"
            case .alwaysAllow: "alwaysAllow"
            case .alwaysDeny: "alwaysDeny"
            @unknown default: "unknown(\(pb.accessBehavior.rawValue))"
            }
        }
        func timed<T>(_ f: () -> T) -> (T, Double) {
            let t = DispatchTime.now().uptimeNanoseconds
            let r = f()
            return (r, Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        log("date=\(Date())")
        log("accessBehavior(start)=\(behavior())")
        let (cc, tcc) = timed { pb.changeCount }
        log("changeCount=\(cc) in \(String(format: "%.2f", tcc)) ms")
        log("accessBehavior(after changeCount)=\(behavior())")
        let (types, tt) = timed { pb.types ?? [] }
        log("types.count=\(types.count) in \(String(format: "%.2f", tt)) ms")
        log("accessBehavior(after types)=\(behavior())")
        let (itemTypes, tit) = timed { pb.pasteboardItems?.first?.types ?? [] }
        log("items[0].types.count=\(itemTypes.count) in \(String(format: "%.2f", tit)) ms")
        log("accessBehavior(after items.types)=\(behavior())")
        if let first = types.first(where: { !$0.rawValue.hasPrefix("dyn.") }) ?? types.first {
            let (data, td) = timed { pb.data(forType: first) }
            log("data(forType: <first>) -> \(data.map { "\($0.count) bytes" } ?? "nil") in \(String(format: "%.2f", td)) ms")
        } else {
            log("no types to read")
        }
        log("accessBehavior(after data)=\(behavior())")
        let (s, ts) = timed { pb.string(forType: .string) }
        log("string(forType:) -> \(s.map { "\($0.count) chars" } ?? "nil") in \(String(format: "%.2f", ts)) ms")
        log("accessBehavior(end)=\(behavior())")
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClipStack", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("probe.txt"), atomically: true, encoding: .utf8)
    }
}
