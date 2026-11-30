import AppKit
import Combine
import ClipSystem
import KeyboardShortcuts
import SwiftUI

@MainActor
enum OnboardingWindowFactory {
    static func make(app: AppDelegate) -> NSWindow {
        let host = NSHostingController(rootView: OnboardingView(app: app))
        let window = NSWindow(contentViewController: host)
        window.title = "Добро пожаловать в ClipStack"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        return window
    }
}

/// Первый запуск: «Универсальный доступ», доступ к буферу, автозапуск, горячая клавиша (раздел 11).
struct OnboardingView: View {
    let app: AppDelegate
    @State private var trusted = Permissions.isAccessibilityTrusted
    @State private var pasteboard = Permissions.pasteboardAccess
    @State private var login = LoginItem.isEnabled
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("ClipStack хранит историю буфера обмена только на этом Mac — без сети и аналитики.")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            step(done: trusted, title: "Универсальный доступ",
                 text: "Нужен для автоматической вставки (⌘V) и мгновенного звука по ⌘C. Без него элемент просто кладётся в буфер.") {
                Button("Открыть настройки") {
                    Permissions.requestAccessibility()
                    Permissions.openAccessibilitySettings()
                }
            }
            step(done: !Permissions.isPasteboardRestricted, title: "Доступ к буферу обмена",
                 text: Permissions.isPasteboardRestricted
                    ? "Система ограничивает чтение буфера (\(pasteboard)). Разрешите ClipStack в «Конфиденциальность и безопасность → Вставка из других приложений»."
                    : "Чтение разрешено (\(pasteboard)).") {
                if Permissions.isPasteboardRestricted {
                    Button("Открыть настройки") { Permissions.openPasteboardSettings() }
                }
            }
            step(done: login, title: "Автозапуск", text: "Запускать ClipStack при входе в систему.") {
                Toggle("", isOn: $login).labelsHidden().toggleStyle(.switch)
                    .onChange(of: login) { _, on in
                        try? LoginItem.configure(launchAtLogin: on, restartAfterCrash: false)
                        login = LoginItem.isEnabled
                    }
            }
            VStack(alignment: .leading, spacing: 6) {
                KeyboardShortcuts.Recorder("Горячая клавиша истории:", name: .togglePanel)
                if Permissions.isRunning(bundleIDContaining: "pastenow") {
                    Text("Запущен PasteNow и, вероятно, держит ⇧⌘V, поэтому ClipStack пока открывается по ⌥⌘V. Закройте PasteNow и назначьте ⇧⌘V здесь или в настройках.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Готово") { app.finishOnboarding() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onReceive(timer) { _ in
            trusted = Permissions.isAccessibilityTrusted
            pasteboard = Permissions.pasteboardAccess
        }
    }

    private func step<A: View>(done: Bool, title: String, text: String, @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .secondary)
                .font(.title2)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold))
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            action()
        }
    }
}
