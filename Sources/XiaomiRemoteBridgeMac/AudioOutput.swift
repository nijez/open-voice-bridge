import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import OVBObjCSupport

struct AudioDeviceInfo: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum CoreAudioDeviceCatalog {
    static func outputDevices() -> [AudioDeviceInfo] {
        devices(scope: kAudioDevicePropertyScopeOutput)
    }

    static func inputDevices() -> [AudioDeviceInfo] {
        devices(scope: kAudioDevicePropertyScopeInput)
    }

    /// UID of the current system default input device, or `nil` if none is set.
    /// Read only — the app never changes the system default input.
    static func defaultInputDeviceUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != 0 else { return nil }
        return stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    private static func devices(scope: AudioObjectPropertyScope) -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        ) == noErr else { return [] }

        return deviceIDs.compactMap { deviceID in
            guard channelCount(for: deviceID, scope: scope) > 0,
                  let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID, selector: kAudioObjectPropertyName)
            else { return nil }
            return AudioDeviceInfo(id: deviceID, uid: uid, name: name)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func uid(of deviceID: AudioDeviceID) -> String? {
        stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    private static func stringProperty(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr else { return nil }
        // Device UID / name are returned retained (+1) ("the caller is responsible
        // for releasing", AudioHardwareBase.h); taking them unretained leaked one
        // CFString per call.
        return value?.takeRetainedValue() as String?
    }

    private static func channelCount(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size)
        else { return 0 }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

final class VirtualAudioOutput {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let diagnostics: AudioPathDiagnostics
    private let sourceFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    /// Device the current route was built for (nil when there is no route).
    private(set) var selectedDevice: AudioDeviceInfo?
    private(set) var status = "未选择语音输出设备"

    /// The device the user selected. Unlike `selectedDevice` it survives route
    /// rebuilds, so a lost route is always rebuilt toward the user's choice and
    /// never toward whatever CoreAudio currently treats as the default output.
    private var desiredUID: String?
    /// False from a coreaudiod restart (or a change of the selected device's ID)
    /// until a fresh route replaces the old one.
    private var routeTrusted = true
    private var engineConfigObserver: NSObjectProtocol?
    private var hardwareListener: AudioObjectPropertyListenerBlock?
    /// The single pending repair attempt; nil while the route is healthy.
    private var repairWork: DispatchWorkItem?
    private var failedRepairs = 0
    /// Number of route builds after the initial `configure`; diagnostics/tests.
    private(set) var rebuildCount = 0

    /// Called asynchronously on the main queue whenever the route was lost or
    /// restored, so the UI status never keeps claiming a route that is gone.
    /// Always deferred, so it never re-enters a sample-delivery callback.
    var onRouteStatusChange: (() -> Void)?

    private static let hardwareSelectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyServiceRestarted,
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultOutputDevice,
    ]

    init(diagnostics: AudioPathDiagnostics = AudioPathDiagnostics()) {
        self.diagnostics = diagnostics
    }

    deinit {
        stop()
    }

    /// Current output routing, used by the local-microphone feedback-loop guard.
    /// Reports the device CoreAudio actually renders to, not the one we asked for.
    var currentOutput: (uid: String, isRunning: Bool) {
        guard let actual = actualOutputDeviceID() else { return ("", false) }
        let uid = actual == selectedDevice?.id
            ? selectedDevice?.uid
            : CoreAudioDeviceCatalog.uid(of: actual)
        // A distrusted route is not a usable output, even if its engine runs.
        return (uid ?? "", engine?.isRunning == true && routeTrusted)
    }

    /// UID of the device the engine's output unit is really bound to.
    func actualOutputUID() -> String? {
        actualOutputDeviceID().flatMap(CoreAudioDeviceCatalog.uid(of:))
    }

    /// Device ID the output unit reports. Cheap (no CoreAudio string lookup), so
    /// it is safe to call for every 20 ms voice buffer.
    private func actualOutputDeviceID() -> AudioDeviceID? {
        guard let unit = engine?.outputNode.audioUnit else { return nil }
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &size
        ) == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    private func routeVerdict() -> OutputRouteGuard.Verdict {
        OutputRouteGuard.verdict(
            hasSelection: desiredUID?.isEmpty == false,
            boundID: selectedDevice?.id,
            actualID: actualOutputDeviceID(),
            engineRunning: engine?.isRunning == true,
            routeTrusted: routeTrusted
        )
    }

    @discardableResult
    func configure(deviceUID: String) -> Bool {
        stop()
        guard !deviceUID.isEmpty else {
            status = "未选择语音输出设备"
            return false
        }
        desiredUID = deviceUID
        startHardwareListener()
        let built = buildRoute()
        if !built {
            // Keep trying in the background, e.g. until the device is plugged in.
            scheduleRepair(reason: "configure")
        }
        return built
    }

    /// Gate in front of every scheduled buffer. Never rebuilds synchronously:
    /// callers sit on the 20 ms voice path (CoreBluetooth delegate on main), and
    /// an engine start can block for a long time. A broken route drops the audio
    /// and makes sure a repair is scheduled.
    private func ensureRoute() -> Bool {
        switch routeVerdict() {
        case .deliver:
            // The player may have been silenced while the route looked wrong.
            if let player, !player.isPlaying, !Self.startPlayer(player) {
                refusedPlayerStart()
                return false
            }
            return true
        case .reject:
            return false
        case .repair:
            silenceRoute()
            scheduleRepair(reason: "pre_render")
            return false
        }
    }

    /// Drops voice already queued on a route found to be wrong, so the backlog
    /// does not keep playing on the wrong device until the repair runs.
    private func silenceRoute() {
        guard let player, player.isPlaying else { return }
        player.stop()
        AppLogger.shared.write("AUDIO ROUTE silenced")
    }

    /// Lets the UI ask for a repair (e.g. the test-tone button on a dead route).
    func repairRouteIfNeeded() {
        if routeVerdict() == .repair {
            scheduleRepair(reason: "user_request")
        }
    }

    private func notifyRouteStatusChange() {
        guard let callback = onRouteStatusChange else { return }
        DispatchQueue.main.async(execute: callback)
    }

    /// Builds a fresh engine on the desired device, resolving the UID to the
    /// *current* device ID (IDs change when coreaudiod restarts). Fails closed:
    /// if CoreAudio does not report rendering on that device, nothing runs.
    @discardableResult
    private func buildRoute() -> Bool {
        teardownEngine()
        guard let deviceUID = desiredUID, !deviceUID.isEmpty else {
            status = "未选择语音输出设备"
            return false
        }
        guard let device = CoreAudioDeviceCatalog.outputDevices().first(where: { $0.uid == deviceUID }) else {
            status = "所选语音输出设备不可用（已停止输出，不会改用其他设备）"
            AppLogger.shared.write("AUDIO ROUTE lost reason=device_missing")
            return false
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: sourceFormat)

        guard let outputUnit = engine.outputNode.audioUnit else {
            status = "无法打开 CoreAudio 输出单元"
            return false
        }
        var deviceID = device.id
        let result = AudioUnitSetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard result == noErr else {
            status = "无法选择音频设备（错误 \(result)）"
            return false
        }

        // Observe before starting: a device that is still settling can stop the
        // engine within milliseconds of start(), and that change must not be missed.
        observeConfigurationChanges(of: engine)
        do {
            engine.prepare()
            try engine.start()
        } catch {
            engine.stop()
            removeConfigurationObserver()
            status = "启动音频输出失败：\(error.localizedDescription)"
            AppLogger.shared.write("AUDIO ERROR start_failed=\(error.localizedDescription)")
            return false
        }
        self.engine = engine
        self.player = player
        selectedDevice = device
        guard Self.startPlayer(player) else {
            teardownEngine()
            status = "语音输出未能连接到所选设备（已停止输出，不会改用其他设备）"
            AppLogger.shared.write("AUDIO ROUTE lost reason=player_start_refused")
            return false
        }
        // A fresh engine bound to the current device ID is trusted on its own
        // merits; it is verified right here.
        routeTrusted = true
        guard routeVerdict() == .deliver else {
            let running = engine.isRunning
            let onDevice = actualOutputDeviceID() == device.id
            teardownEngine()
            status = "语音输出未能连接到所选设备（已停止输出，不会改用其他设备）"
            AppLogger.shared.write("AUDIO ROUTE lost reason=bind_mismatch running=\(running) on_device=\(onDevice)")
            return false
        }
        status = "语音输出：\(device.name)"
        // Log de-identified: the device name/UID is shown in the UI status
        // above but must never be written to the on-disk log.
        AppLogger.shared.write("AUDIO READY")
        return true
    }

    // MARK: Route change detection and repair

    /// AVAudioEngine stops on a configuration change (sample-rate switch,
    /// device reset) and does not restart itself. Repaired only if the route is
    /// actually broken: a settling device posts several of these, and
    /// rebuilding on each one made every new engine catch the next one.
    private func observeConfigurationChanges(of engine: AVAudioEngine) {
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.checkRoute(reason: "engine_configuration")
        }
    }

    private func startHardwareListener() {
        guard hardwareListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
            let selectors = (0 ..< Int(count)).map { addresses[$0].mSelector }
            self?.handleHardwareEvent(
                serviceRestarted: selectors.contains(kAudioHardwarePropertyServiceRestarted)
            )
        }
        for selector in Self.hardwareSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let result = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
            if result != noErr {
                // The per-buffer device check still guards rendering; this only
                // loses the early warning for this event type.
                AppLogger.shared.write("AUDIO ROUTE listener_failed selector=\(selector) status=\(result)")
            }
        }
        hardwareListener = listener
    }

    private func stopHardwareListener() {
        guard let listener = hardwareListener else { return }
        for selector in Self.hardwareSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
        }
        hardwareListener = nil
    }

    /// Main queue. Internal so tests can drive it without changing real devices.
    ///
    /// - coreaudiod restart: every device is re-registered and the old output
    ///   unit falls back to the default output (the echo). Its read-back cannot
    ///   be trusted, so audio is held until a fresh route is built.
    /// - device list / default output change: only distrust the route if the
    ///   selected device's ID changed or it disappeared; otherwise just check.
    ///   AirPods connecting or a default-output switch must not cut live voice.
    func handleHardwareEvent(serviceRestarted: Bool) {
        guard let desiredUID, !desiredUID.isEmpty else { return }
        if serviceRestarted {
            // AudioHardware.h: after a service reset, listeners the client added
            // must be re-established.
            stopHardwareListener()
            startHardwareListener()
        }
        // A device event may mean the device is back: retry soon, not on the
        // slow cadence a long outage settled into.
        if failedRepairs > 0 {
            repairWork?.cancel()
            repairWork = nil
            failedRepairs = 0
        }
        let currentID = CoreAudioDeviceCatalog.outputDevices().first { $0.uid == desiredUID }?.id
        if serviceRestarted || (selectedDevice != nil && currentID != selectedDevice?.id) {
            if routeTrusted {
                routeTrusted = false
                AppLogger.shared.write("AUDIO ROUTE distrusted reason=\(serviceRestarted ? "service_restarted" : "device_id_changed")")
                status = "正在重新连接语音输出设备…"
                silenceRoute()
                notifyRouteStatusChange()
            }
        }
        checkRoute(reason: serviceRestarted ? "service_restarted" : "hardware_change")
    }

    private func checkRoute(reason: String) {
        if routeVerdict() == .repair {
            scheduleRepair(reason: reason)
        }
    }

    /// At most one repair is pending at any time; attempts are spaced by
    /// `RouteRepairSchedule` and continue until the route delivers or the
    /// output is stopped. Never more than one rebuild per second.
    private func scheduleRepair(reason: String) {
        guard repairWork == nil, desiredUID?.isEmpty == false else { return }
        let delay = RouteRepairSchedule.delay(afterFailedAttempts: failedRepairs)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.repairWork = nil
            guard self.desiredUID?.isEmpty == false else { return }
            guard self.routeVerdict() == .repair else {
                self.failedRepairs = 0
                return
            }
            AppLogger.shared.write("AUDIO ROUTE rebuild reason=\(reason) attempt=\(self.failedRepairs)")
            self.rebuildCount += 1
            if self.buildRoute() {
                self.failedRepairs = 0
            } else {
                self.failedRepairs += 1
                self.scheduleRepair(reason: reason)
            }
            self.notifyRouteStatusChange()
        }
        repairWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var isReadyForTestTone: Bool {
        routeVerdict() == .deliver
    }

    /// Schedules the test tone and reports actual playback completion via `scheduleBuffer`'s
    /// `.dataPlayedBack` callback rather than a fixed timer. `completion` receives `true` only
    /// when the tone finished sounding; `false` if it was cut short (device torn down, real
    /// voice preempted it, etc.). Returns `false` immediately if scheduling never happened.
    @discardableResult
    func playTestTone(completion: @escaping (Bool) -> Void) -> Bool {
        guard ensureRoute(),
              let player,
              let buffer = makeBuffer(samples: TestToneGenerator.samples(sampleRate: sourceFormat.sampleRate))
        else { return false }
        player.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { callbackType in
            completion(callbackType == .dataPlayedBack)
        }
        return true
    }

    /// Flushes any buffer currently queued on the player node (including an in-flight test
    /// tone) so real RC003 voice audio scheduled right after this call is not delayed behind it.
    func cancelTestTone() {
        flushPlayer()
    }

    private func makeBuffer(samples: [Int16]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        for index in samples.indices {
            channel[index] = Float(samples[index]) / Float(Int16.max)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    @discardableResult
    func enqueue(
        samples: [Int16],
        diagnosticsSession: AudioPathDiagnostics.Session? = nil
    ) -> Bool {
        guard ensureRoute(), let player, let buffer = makeBuffer(samples: samples) else {
            if let diagnosticsSession {
                diagnostics.recordQueueRejected(for: diagnosticsSession)
            }
            return false
        }
        guard let diagnosticsSession else {
            player.scheduleBuffer(buffer)
            return true
        }
        diagnostics.recordQueueAccepted(samples: samples, for: diagnosticsSession)
        if let watermark = diagnostics.requestPlaybackWatermark(for: diagnosticsSession) {
            player.scheduleBuffer(
                buffer,
                at: nil,
                options: [],
                completionCallbackType: .dataPlayedBack
            ) { [weak self] callbackType in
                guard callbackType == .dataPlayedBack else { return }
                self?.diagnostics.recordPlaybackWatermarkCompleted(watermark)
            }
        } else {
            player.scheduleBuffer(buffer)
        }
        return true
    }

    func endSession(diagnosticsSession: AudioPathDiagnostics.Session) {
        diagnostics.endSession(diagnosticsSession)
        flushPlayer()
    }

    /// Flushes shared playback when no RC003 diagnostic session owns it (for
    /// example the test-tone helper). It deliberately cannot update the remote
    /// diagnostics, so local audio never contaminates RC003 status.
    func endSession() {
        flushPlayer()
    }

    /// Flushes PCM already queued on the player node — used when the local
    /// microphone session ends or is preempted so no residual local audio plays
    /// after RC003 takes over.
    func flushPending() {
        flushPlayer()
    }

    private func flushPlayer() {
        guard let player, engine?.isRunning == true else { return }
        player.stop()
        player.reset()
        if !Self.startPlayer(player) {
            refusedPlayerStart()
        }
    }

    /// The engine may still look healthy when AVFAudio refuses to start the
    /// player; distrust the route so the repair really rebuilds it instead of
    /// finding `.deliver` and leaving every later buffer to fail the same way.
    private func refusedPlayerStart() {
        routeTrusted = false
        scheduleRepair(reason: "player_start_refused")
    }

    func stop() {
        desiredUID = nil
        status = "未选择语音输出设备"
        routeTrusted = true
        repairWork?.cancel()
        repairWork = nil
        failedRepairs = 0
        stopHardwareListener()
        teardownEngine()
    }

    private func removeConfigurationObserver() {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
            self.engineConfigObserver = nil
        }
    }

    private func teardownEngine() {
        removeConfigurationObserver()
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        selectedDevice = nil
    }

    /// Starts a player without letting AVFAudio abort the app. `play()` raises
    /// an Objective-C exception (uncatchable in Swift) when its engine is not in
    /// a playable state, which a device reset can cause at any moment between
    /// our own checks and the call (crash 2026-12-17 05:42 during a coreaudiod
    /// restart). A refused start is reported as false and handled like any
    /// other broken route.
    static func startPlayer(_ player: AVAudioPlayerNode) -> Bool {
        var reason: NSString?
        let started = OVBStartPlayerCatchingException(player, &reason)
        if !started {
            AppLogger.shared.write("AUDIO ERROR player_start_refused reason=\(reason ?? "unknown")")
        }
        return started && player.isPlaying
    }

    // MARK: Test hooks (tests only; production code never calls these)

    /// Rebinds the running engine to another device, reproducing the drift a
    /// coreaudiod restart causes.
    func forceOutputDeviceForTesting(_ deviceID: AudioDeviceID) {
        guard let unit = engine?.outputNode.audioUnit else { return }
        var id = deviceID
        AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    func handleRefusedPlayerStartForTesting() {
        refusedPlayerStart()
    }

    var isPlayerActiveForTesting: Bool {
        player?.isPlaying == true
    }

    /// Points the selection at another UID (e.g. one that does not exist, to
    /// make the selected device look unplugged, or back to restore it).
    func setDesiredDeviceForTesting(uid: String) {
        desiredUID = uid
    }
}
