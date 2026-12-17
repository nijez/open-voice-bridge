import CoreAudio
import Foundation

/// Decides whether voice PCM may be rendered right now.
///
/// Invariant: audio from the remote (or the local Fn microphone) is only ever
/// rendered on the device the user selected. AVAudioEngine can silently end up
/// elsewhere — after coreaudiod restarts its HAL output unit falls back to the
/// system default output (the built-in speakers), so the user hears their own
/// voice back as an echo. Anything other than "running, trusted, and bound to
/// the device the route was built for" therefore means: drop and repair.
enum OutputRouteGuard {
    enum Verdict: Equatable {
        /// Running on the selected device: render.
        case deliver
        /// Stopped, distrusted or on the wrong device: drop and repair.
        case repair
        /// Nothing is selected: drop, there is nothing to repair.
        case reject
    }

    /// - Parameters:
    ///   - hasSelection: the user selected an output device.
    ///   - boundID: device ID the current route was built for (nil: no route).
    ///   - actualID: device ID the output unit reports it renders to.
    ///   - routeTrusted: false after coreaudiod restarted or the selected
    ///     device's ID changed, until a fresh route replaces the old one; the
    ///     read-back of a pre-restart unit cannot be relied on.
    static func verdict(
        hasSelection: Bool,
        boundID: AudioDeviceID?,
        actualID: AudioDeviceID?,
        engineRunning: Bool,
        routeTrusted: Bool
    ) -> Verdict {
        guard hasSelection else { return .reject }
        guard routeTrusted, engineRunning, let boundID, actualID == boundID else { return .repair }
        return .deliver
    }
}

/// Spacing of route-repair attempts while the route stays broken: quick at
/// first (a device usually settles within a few seconds), then slower so a
/// device that is gone for good costs one cheap check every few seconds.
/// One attempt at a time, so repairs can never pile up into a storm.
enum RouteRepairSchedule {
    static let firstDelay: TimeInterval = 0.3
    static let fastInterval: TimeInterval = 1
    static let slowInterval: TimeInterval = 5
    static let fastAttempts = 10

    static func delay(afterFailedAttempts failures: Int) -> TimeInterval {
        if failures <= 0 { return firstDelay }
        return failures < fastAttempts ? fastInterval : slowInterval
    }
}
