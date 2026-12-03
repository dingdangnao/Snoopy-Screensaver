import AppKit
import Foundation

/// Compile with core sources and SnoopyConfigurationController only.
/// This bridge substitute keeps the test completely local and credential-free.
@MainActor
enum SnoopyCompanionBridge {
    static var applicationURL: URL? { nil }
    static let stateNotification = Notification.Name("com.dingdangnao.snoopy.test.handoff")
    static var openCalls = 0
    static var completions: [(Bool) -> Void] = []
    static func openSettings(completion: @escaping (Bool) -> Void) {
        openCalls += 1
        completions.append(completion)
    }
    static func setUsage(id: String, active: Bool, kind: String) {}
    static func send(command: String) {}
    static func openAssetDirectory() {}
    static func credentialIsReadable(provider: String) async throws -> Bool { false }
    static func storeCredential(provider: String, key: String) async throws {
        throw NSError(domain: "SettingsHandoffSmoke", code: 1)
    }
}

@main
@MainActor
enum SettingsHandoffSmoke {
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let controller = SnoopySettingsHandoffController()
        let parent = makeWindow("Handoff Host")
        parent.makeKeyAndOrderFront(nil)
        let first = controller.window
        run(0.1)
        try require(SnoopyCompanionBridge.openCalls == 0, "handoff started before host presentation")
        try require(controller.window === first, "reentrant getter replaced handoff window")
        parent.beginSheet(first)
        run(0.2)
        try require(SnoopyCompanionBridge.openCalls == 1, "host sheet did not trigger one automatic handoff")
        _ = controller.window
        run(0.1)
        try require(SnoopyCompanionBridge.openCalls == 1, "reentrant getter duplicated handoff")
        SnoopyCompanionBridge.completions.removeFirst()(true)
        run(0.2)
        try require(parent.attachedSheet == nil && !first.isVisible, "successful handoff did not end document sheet")
        var passed = ["returns_stable_sheet_and_waits_for_host", "successful_handoff_ends_document_sheet"]

        let retry = controller.window
        parent.beginSheet(retry)
        run(0.2)
        SnoopyCompanionBridge.completions.removeFirst()(false)
        run(0.1)
        try require(parent.attachedSheet === retry && retry.isVisible, "failed handoff hid the fallback sheet")
        let open = try button(L("打开设置"), in: retry)
        try require(open.isEnabled, "failed handoff disabled retry")
        if let path = ProcessInfo.processInfo.environment["SNOOPY_HANDOFF_SCREENSHOT"], path.hasPrefix("/private/tmp/"),
           let content = retry.contentView, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.layoutSubtreeIfNeeded()
            content.cacheDisplay(in: content.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
        }
        try perform(open)
        try require(SnoopyCompanionBridge.openCalls == 3, "retry did not open settings again")
        SnoopyCompanionBridge.completions.removeFirst()(true)
        run(0.2)
        try require(parent.attachedSheet == nil && !retry.isVisible, "retry success left the sheet open")
        passed.append("failed_handoff_stays_visible_and_retry_succeeds")

        let cancellable = controller.window
        parent.beginSheet(cancellable)
        run(0.2)
        let lateCompletion = SnoopyCompanionBridge.completions.removeFirst()
        try perform(button(L("关闭"), in: cancellable))
        run(0.1)
        try require(parent.attachedSheet == nil && !cancellable.isVisible, "cancel did not close host sheet")
        let unrelated = makeWindow("Unrelated Modal")
        var unrelatedSurvived = false
        let check = Timer(timeInterval: 0.1, repeats: false) { _ in
            lateCompletion(true)
        }
        let stop = Timer(timeInterval: 0.3, repeats: false) { _ in
            unrelatedSurvived = NSApp.modalWindow === unrelated
            NSApp.stopModal(withCode: .cancel)
        }
        RunLoop.main.add(check, forMode: .modalPanel)
        RunLoop.main.add(stop, forMode: .modalPanel)
        _ = NSApp.runModal(for: unrelated)
        unrelated.orderOut(nil)
        try require(unrelatedSurvived, "late completion stopped another window's modal session")
        passed.append("cancelled_handoff_cannot_stop_another_modal")

        let modal = controller.window
        var modalTimedOut = false
        let complete = Timer(timeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                if !SnoopyCompanionBridge.completions.isEmpty {
                    SnoopyCompanionBridge.completions.removeFirst()(true)
                }
            }
        }
        let timeout = Timer(timeInterval: 2, repeats: false) { _ in
            modalTimedOut = true
            NSApp.stopModal(withCode: .abort)
        }
        RunLoop.main.add(complete, forMode: .modalPanel)
        RunLoop.main.add(timeout, forMode: .modalPanel)
        let result = NSApp.runModal(for: modal)
        complete.invalidate(); timeout.invalidate()
        try require(!modalTimedOut && result == .OK && !modal.isVisible, "successful handoff did not end own app-modal session")
        passed.append("successful_handoff_ends_own_app_modal_session")
        parent.orderOut(nil)
        let data = try JSONSerialization.data(withJSONObject: ["passed": passed, "count": passed.count,
                                                               "usesInMemoryBridge": true], options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func makeWindow(_ title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = title
        return window
    }
    static func button(_ title: String, in window: NSWindow) throws -> NSButton {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        guard let content = window.contentView,
              let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
            throw failure("expected handoff button missing")
        }
        return button
    }
    static func perform(_ control: NSControl) throws {
        guard let action = control.action, NSApp.sendAction(action, to: control.target, from: control) else {
            throw failure("control action could not be dispatched")
        }
    }
    static func run(_ duration: TimeInterval) { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(duration)) } }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw failure(message) } }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "SettingsHandoffSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
