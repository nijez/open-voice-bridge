import AppKit

/// Closes window-modal sheets before the app terminates.
///
/// AppKit refuses to terminate while a window has a sheet it cannot dismiss on
/// its own (any NSAlert with more than one button, or a custom sheet such as
/// the SwiftUI shortcut recorder). It logs "App termination blocked by modal
/// sheet", answers a quit Apple event with userCanceledErr (-128), and aborts
/// `NSApp.terminate(_:)` without ever calling `applicationShouldTerminate`.
/// The HID permission reminder is such a sheet, and it can sit unnoticed on a
/// Settings window behind other apps, so every quit path — the status-bar
/// menu, Dock/AppleScript/`NSRunningApplication.terminate()`, and SIGTERM
/// (which `forceTerminate()` sends and this app maps to a graceful terminate)
/// — must clear sheets first.
@MainActor
enum TerminationSheetCloser {
    /// Ends every attached sheet with `.cancel`. Completion handlers still
    /// run; for the HID reminder that only dismisses it for this launch,
    /// because `.cancel` is not its first-button (open Settings) response.
    /// Returns the number of sheets closed.
    @discardableResult
    static func closeAttachedSheets(in windows: [NSWindow]) -> Int {
        var closed = 0
        // Innermost first: a sheet that itself hosts a sheet must not be
        // ended while its child is still attached.
        for window in windows.sorted(by: { sheetDepth($0) > sheetDepth($1) }) {
            // Sheets can stack; bound the loop in case a sheet refuses to end.
            var remaining = 8
            while let sheet = window.attachedSheet, remaining > 0 {
                window.endSheet(sheet, returnCode: .cancel)
                remaining -= 1
                guard window.attachedSheet !== sheet else { break }
                closed += 1
            }
        }
        return closed
    }

    private static func sheetDepth(_ window: NSWindow) -> Int {
        var depth = 0
        var current = window.sheetParent
        while let parent = current, depth < 16 {
            depth += 1
            current = parent.sheetParent
        }
        return depth
    }
}
