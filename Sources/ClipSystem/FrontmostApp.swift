import AppKit
import ClipCore
import Synchronization

/// Активное приложение — отслеживается уведомлениями NSWorkspace на главном потоке,
/// читается с любой очереди без обращения к AppKit.
public final class FrontmostAppTracker: Sendable {
    private let current = Mutex<(app: SourceApp?, pid: pid_t)>((nil, 0))
    private let ownBundleID = Bundle.main.bundleIdentifier

    public init() {}

    @MainActor
    public func start() {
        update(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let info = app.map { (SourceApp(bundleID: $0.bundleIdentifier ?? "pid.\($0.processIdentifier)",
                                            name: $0.localizedName ?? $0.bundleIdentifier ?? "?"), $0.processIdentifier) }
            self?.set(info)
        }
    }

    @MainActor
    private func update(_ app: NSRunningApplication?) {
        set(app.map { (SourceApp(bundleID: $0.bundleIdentifier ?? "pid.\($0.processIdentifier)",
                                 name: $0.localizedName ?? $0.bundleIdentifier ?? "?"), $0.processIdentifier) })
    }

    private func set(_ info: (SourceApp, pid_t)?) {
        current.withLock { $0 = (info?.0, info?.1 ?? 0) }
    }

    public var app: SourceApp? { current.withLock { $0.app } }
    public var pid: pid_t { current.withLock { $0.pid } }
}
