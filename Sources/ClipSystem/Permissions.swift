import AppKit
import ApplicationServices
import ServiceManagement

public enum Permissions {
    public static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Показывает системный запрос «Универсального доступа» (если ещё не выдан).
    @discardableResult
    public static func requestAccessibility() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    @MainActor
    public static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    /// «Конфиденциальность и безопасность → Вставка из других приложений».
    @MainActor
    public static func openPasteboardSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")
    }

    @MainActor
    public static func openLoginItemsSettings() {
        open("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
    }

    @MainActor
    private static func open(_ s: String) {
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }

    public static var pasteboardAccess: String { SystemPasteboard(.general).accessBehaviorDescription }
    public static var isPasteboardRestricted: Bool { SystemPasteboard(.general).isAccessRestricted }

    public static func isRunning(bundleIDContaining needle: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            ($0.bundleIdentifier ?? "").localizedCaseInsensitiveContains(needle)
        }
    }
}

/// Автозапуск через `SMAppService.mainApp` — без отдельного помощника.
/// «Перезапуск после сбоя» — `SMAppService.agent` с `KeepAlive { SuccessfulExit = false }`;
/// агент сам запускает приложение при входе, поэтому mainApp при нём снимается (иначе двойной запуск).
public enum LoginItem {
    public static let agentPlistName = "local.clipstack.agent.plist"
    static var agent: SMAppService { SMAppService.agent(plistName: agentPlistName) }

    public static var isEnabled: Bool { SMAppService.mainApp.status == .enabled || agent.status == .enabled }
    public static var restartAfterCrashEnabled: Bool { agent.status == .enabled }

    public static var statusDescription: String {
        if agent.status == .enabled { return "включён, с перезапуском после сбоя" }
        if agent.status == .requiresApproval || SMAppService.mainApp.status == .requiresApproval {
            return "ждёт подтверждения в «Объектах входа»"
        }
        switch SMAppService.mainApp.status {
        case .enabled: return "включён"
        case .notRegistered: return "выключен"
        case .notFound: return "не найден (приложение не в /Applications?)"
        default: return "неизвестно"
        }
    }

    public static func configure(launchAtLogin: Bool, restartAfterCrash: Bool) throws {
        if launchAtLogin && restartAfterCrash {
            if agent.status != .enabled { try agent.register() }
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
        } else if launchAtLogin {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            if agent.status == .enabled { try agent.unregister() }
        } else {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            if agent.status == .enabled { try agent.unregister() }
        }
    }
}
