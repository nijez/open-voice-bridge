import Foundation

/// Decides whether the voice output is really still feeding the device the user picked.
///
/// `AVAudioEngine.isRunning` is not that answer. When CoreAudio restarts — installing or
/// reloading a HAL driver is enough — a running engine keeps the AudioDeviceID it was
/// given while that ID now names a different device or names nothing at all. The engine
/// accepts every buffer and plays it into that dead binding, so the bridge looks healthy,
/// the settings UI keeps naming the right device, and the target app records digital
/// silence.
enum AudioOutputBinding {
    /// `requestedUID` is what the user picked; `boundUID` is the device the audio unit
    /// reports it is using, resolved to a UID, or nil when that binding cannot be read.
    /// Comparing UIDs rather than device IDs means a renumbered device is judged by
    /// identity: the stale number resolves to something else or to nothing, so the
    /// binding is rebuilt instead of trusted.
    static func isHealthy(engineRunning: Bool, requestedUID: String, boundUID: String?) -> Bool {
        guard engineRunning, !requestedUID.isEmpty, let boundUID else { return false }
        return boundUID == requestedUID
    }
}
