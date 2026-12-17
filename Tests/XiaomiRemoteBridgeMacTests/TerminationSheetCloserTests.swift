import AppKit
import Testing
@testable import XiaomiRemoteBridgeMac

@MainActor
@Suite("Termination sheet closer", .serialized)
struct TerminationSheetCloserTests {
    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    // AppKit vetoes every quit path ("App termination blocked by modal sheet")
    // while a multi-button alert is attached, without consulting
    // applicationShouldTerminate, so the sheet must be gone before terminate.
    @Test func closesTwoButtonAlertSheetWithoutChoosingItsFirstButton() {
        let window = makeWindow()
        defer { window.close() }
        let alert = NSAlert()
        alert.messageText = "permission reminder"
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Later")
        var response: NSApplication.ModalResponse?
        alert.beginSheetModal(for: window) { response = $0 }
        #expect(window.attachedSheet != nil)

        let closed = TerminationSheetCloser.closeAttachedSheets(in: [window])

        #expect(closed == 1)
        #expect(window.attachedSheet == nil)
        #expect(response != nil)
        #expect(response != .alertFirstButtonReturn)
    }

    @Test func closesPlainSheetsAndIgnoresWindowsWithoutOne() {
        let host = makeWindow()
        let idle = makeWindow()
        let sheet = makeWindow()
        defer { [host, idle, sheet].forEach { $0.close() } }
        var response: NSApplication.ModalResponse?
        host.beginSheet(sheet) { response = $0 }

        let closed = TerminationSheetCloser.closeAttachedSheets(in: [idle, host, sheet])

        #expect(closed == 1)
        #expect(host.attachedSheet == nil)
        #expect(response == .cancel)
    }

    @Test func closesNestedSheetsInnermostFirstWhateverTheWindowOrder() {
        let host = makeWindow()
        let outer = makeWindow()
        let inner = makeWindow()
        defer { [host, outer, inner].forEach { $0.close() } }
        var endedOrder: [String] = []
        host.beginSheet(outer) { _ in endedOrder.append("outer") }
        outer.beginSheet(inner) { _ in endedOrder.append("inner") }
        #expect(outer.attachedSheet === inner)

        // Parent listed first: a naive pass would end `outer` while `inner`
        // is still attached to it.
        let closed = TerminationSheetCloser.closeAttachedSheets(in: [host, outer, inner])

        #expect(closed == 2)
        #expect(host.attachedSheet == nil)
        #expect(outer.attachedSheet == nil)
        #expect(endedOrder == ["inner", "outer"])
    }

    @Test func returnsZeroWhenNothingIsAttached() {
        let window = makeWindow()
        defer { window.close() }
        #expect(TerminationSheetCloser.closeAttachedSheets(in: [window]) == 0)
    }
}
