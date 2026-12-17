import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import XiaomiRemoteBridgeMac

@Suite("Player start safety")
struct PlayerStartSafetyTests {
    /// 2026-12-17 05:42 crash: the engine was stopped by a settling device
    /// between `engine.start()` and `player.play()`, and AVAudioPlayerNode
    /// raised an Objective-C exception that aborted the app.
    @Test func aPlayerThatAVFAudioRefusesToStartFailsInsteadOfCrashing() {
        // A player without an engine makes AVFAudio raise from the same
        // StartImpl path as the crash ("required condition is false").
        let player = AVAudioPlayerNode()
        #expect(!VirtualAudioOutput.startPlayer(player))
        #expect(!player.isPlaying)
    }

    @Test func aHealthyPlayerStarts() throws {
        // Offline manual rendering: a running engine without touching any real
        // output device (the device suite changes BlackHole's sample rate).
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1_024)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        defer { engine.stop() }
        #expect(VirtualAudioOutput.startPlayer(player))
        #expect(player.isPlaying)
    }
}

@Suite("Output route guard")
struct OutputRouteGuardTests {
    private func verdict(
        hasSelection: Bool = true,
        bound: AudioDeviceID? = 68,
        actual: AudioDeviceID? = 68,
        running: Bool = true,
        trusted: Bool = true
    ) -> OutputRouteGuard.Verdict {
        OutputRouteGuard.verdict(
            hasSelection: hasSelection,
            boundID: bound,
            actualID: actual,
            engineRunning: running,
            routeTrusted: trusted
        )
    }

    @Test func deliversOnlyWhenRunningOnTheBoundDevice() {
        #expect(verdict() == .deliver)
    }

    @Test func repairsWhenTheEngineDriftedToAnotherDevice() {
        // The 2026-12-17 echo: UI said BlackHole, CoreAudio was rendering to the
        // built-in speakers after coreaudiod restarted.
        #expect(verdict(actual: 117) == .repair)
        #expect(verdict(actual: nil) == .repair)
    }

    @Test func repairsWhenStoppedOrWithoutARoute() {
        // A configuration change (e.g. sample-rate switch) stops AVAudioEngine.
        #expect(verdict(running: false) == .repair)
        #expect(verdict(bound: nil, actual: nil, running: false) == .repair)
    }

    @Test func holdsAudioOnADistrustedRouteEvenIfTheReadBackLooksRight() {
        #expect(verdict(trusted: false) == .repair)
    }

    @Test func rejectsWithoutASelectedDevice() {
        #expect(verdict(hasSelection: false) == .reject)
        #expect(verdict(hasSelection: false, running: false) == .reject)
    }

    @Test func repairsAreQuickFirstThenSlowAndNeverFasterThanOnePerSecond() {
        #expect(RouteRepairSchedule.delay(afterFailedAttempts: 0) == RouteRepairSchedule.firstDelay)
        #expect(RouteRepairSchedule.delay(afterFailedAttempts: 1) == 1)
        #expect(RouteRepairSchedule.delay(afterFailedAttempts: RouteRepairSchedule.fastAttempts - 1) == 1)
        #expect(RouteRepairSchedule.delay(afterFailedAttempts: RouteRepairSchedule.fastAttempts) == 5)
        #expect(RouteRepairSchedule.delay(afterFailedAttempts: 1_000) == 5)
    }
}

/// Real-device tests. They need the BlackHole 2ch driver (the documented
/// voice output) plus some other output device, and are skipped otherwise.
/// Main-actor so the output's main-queue callbacks run while a test awaits.
@MainActor
@Suite("Output route on real CoreAudio devices", .serialized)
struct OutputRouteDeviceTests {
    nonisolated static let blackHoleUID = "BlackHole2ch_UID"
    nonisolated static var otherOutput: AudioDeviceInfo? {
        CoreAudioDeviceCatalog.outputDevices().first {
            $0.uid != blackHoleUID && !$0.uid.hasPrefix("CADefaultDeviceAggregate")
        }
    }
    nonisolated static var hasDevices: Bool {
        CoreAudioDeviceCatalog.outputDevices().contains { $0.uid == blackHoleUID } && otherOutput != nil
    }

    /// Configures BlackHole and lets start-up notifications settle.
    private func settledOutput() async throws -> VirtualAudioOutput {
        let output = VirtualAudioOutput()
        #expect(output.configure(deviceUID: Self.blackHoleUID))
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(output.isReadyForTestTone)
        return output
    }

    /// Polls `condition`; records an issue if it never became true.
    private func waitUntil(
        seconds: Double = 6,
        _ what: String,
        _ condition: () -> Bool
    ) async throws {
        var waited = 0.0
        while !condition() {
            if waited >= seconds {
                Issue.record("timed out after \(seconds) s waiting for: \(what)")
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
    }

    @Test(.enabled(if: hasDevices))
    func reportsTheDeviceCoreAudioActuallyRendersTo() {
        let output = VirtualAudioOutput()
        defer { output.stop() }
        #expect(output.configure(deviceUID: Self.blackHoleUID))
        #expect(output.actualOutputUID() == Self.blackHoleUID)
        #expect(output.currentOutput.uid == Self.blackHoleUID)
    }

    @Test(.enabled(if: hasDevices))
    func configureDoesNotRebuildItsOwnFreshRoute() async throws {
        // The new engine's own device-list notification must not tear it down.
        let output = try await settledOutput()
        defer { output.stop() }
        #expect(output.rebuildCount == 0)
    }

    @Test(.enabled(if: hasDevices))
    func dropsVoiceOnAnotherDeviceThenRebindsToTheSelectedOne() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        let other = try #require(Self.otherOutput)

        // Simulate the drift: CoreAudio now renders this engine to another device.
        output.forceOutputDeviceForTesting(other.id)
        #expect(output.actualOutputUID() == other.uid)
        #expect(output.currentOutput.uid == other.uid)
        #expect(!output.isReadyForTestTone)

        // The packet must not be heard on the wrong device, and the repair is
        // asynchronous (never an engine rebuild on the voice path).
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))
        #expect(output.rebuildCount == 0)
        try await waitUntil("route back on BlackHole") { output.isReadyForTestTone }
        #expect(output.actualOutputUID() == Self.blackHoleUID)
        #expect(output.enqueue(samples: [0, 0, 0, 0]))
    }

    @Test(.enabled(if: hasDevices))
    func queuedVoiceIsFlushedTheMomentTheRouteIsFoundWrong() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        let other = try #require(Self.otherOutput)

        // Two seconds of voice already queued when the drift is discovered must
        // not keep playing on the wrong device until the repair runs.
        #expect(output.enqueue(samples: Array(repeating: 1_000, count: 32_000)))
        #expect(output.isPlayerActiveForTesting)
        output.forceOutputDeviceForTesting(other.id)
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))
        #expect(!output.isPlayerActiveForTesting)
    }

    @Test(.enabled(if: hasDevices))
    func serviceRestartFlushesQueuedVoiceImmediately() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        #expect(output.enqueue(samples: Array(repeating: 1_000, count: 32_000)))
        output.handleHardwareEvent(serviceRestarted: true)
        #expect(!output.isPlayerActiveForTesting)
        #expect(!output.currentOutput.isRunning)
        try await waitUntil("fresh route") { output.isReadyForTestTone }
        #expect(output.currentOutput.isRunning)
    }

    @Test(.enabled(if: hasDevices))
    func serviceRestartHoldsAudioUntilAFreshRouteIsBuilt() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        var notifications = 0
        output.onRouteStatusChange = { notifications += 1 }

        // After a coreaudiod restart the read-back may still say BlackHole;
        // the route is distrusted anyway until it has been rebuilt.
        output.handleHardwareEvent(serviceRestarted: true)
        #expect(output.actualOutputUID() == Self.blackHoleUID)
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))
        #expect(output.status == "正在重新连接语音输出设备…")
        #expect(notifications == 0) // never synchronous

        try await waitUntil("fresh route") { output.isReadyForTestTone }
        #expect(output.rebuildCount == 1)
        #expect(notifications >= 1)
        #expect(output.status.hasPrefix("语音输出："))
        #expect(output.enqueue(samples: [0, 0, 0, 0]))
    }

    @Test(.enabled(if: hasDevices))
    func deviceListOrDefaultOutputChangeDoesNotInterruptAHealthyRoute() async throws {
        let output = try await settledOutput()
        defer { output.stop() }

        output.handleHardwareEvent(serviceRestarted: false)
        #expect(output.enqueue(samples: [0, 0, 0, 0]))
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(output.rebuildCount == 0)
        #expect(output.isReadyForTestTone)
    }

    @Test(.enabled(if: hasDevices))
    func neverFallsBackWhileTheDeviceIsGoneAndRecoversWhenItReturns() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        let other = try #require(Self.otherOutput)

        output.forceOutputDeviceForTesting(other.id)
        output.setDesiredDeviceForTesting(uid: "missing-device-uid")
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))
        try await waitUntil("failed repair") { output.rebuildCount >= 1 }
        #expect(!output.currentOutput.isRunning)
        #expect(output.actualOutputUID() == nil)
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))

        // The device comes back: the pending repair schedule picks it up without
        // any further voice packet or device event.
        output.setDesiredDeviceForTesting(uid: Self.blackHoleUID)
        try await waitUntil(seconds: 4, "automatic recovery") { output.isReadyForTestTone }
        #expect(output.actualOutputUID() == Self.blackHoleUID)
    }

    @Test(.enabled(if: hasDevices))
    func restartsAfterAConfigurationChangeWithoutARebuildStorm() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        let device = try #require(CoreAudioDeviceCatalog.outputDevices().first { $0.uid == Self.blackHoleUID })
        let original = try #require(nominalSampleRate(device.id))
        let alternate: Double = original == 48_000 ? 44_100 : 48_000
        defer { _ = setNominalSampleRate(device.id, original) }

        #expect(setNominalSampleRate(device.id, alternate))
        // The switch stops the engine; it must come back on BlackHole by itself.
        try await waitUntil("engine restarted") { output.rebuildCount > 0 && output.isReadyForTestTone }
        // BlackHole may stop a few successive engines while it settles; each of
        // those rebuilds is needed. A working route must not be rebuilt again.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let settled = output.rebuildCount
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(output.rebuildCount == settled)
        #expect(output.isReadyForTestTone)
        #expect(output.actualOutputUID() == Self.blackHoleUID)
    }

    @Test(.enabled(if: hasDevices))
    func aRefusedPlayerStartOnAHealthyLookingRouteForcesARebuild() async throws {
        let output = try await settledOutput()
        defer { output.stop() }
        // AVFAudio refused play() although engine, device and trust look fine:
        // the repair must rebuild instead of finding `.deliver` and idling.
        output.handleRefusedPlayerStartForTesting()
        #expect(!output.enqueue(samples: [0, 0, 0, 0]))
        try await waitUntil("rebuilt route") { output.rebuildCount == 1 && output.isReadyForTestTone }
        #expect(output.enqueue(samples: [0, 0, 0, 0]))
    }

    @Test(.enabled(if: hasDevices))
    func stoppingClearsATransientReconnectStatus() async throws {
        let output = try await settledOutput()
        output.handleHardwareEvent(serviceRestarted: true)
        #expect(output.status == "正在重新连接语音输出设备…")
        output.stop()
        #expect(output.status == "未选择语音输出设备")
    }

    @Test(.enabled(if: hasDevices))
    func deviceUIDLookupsDoNotLeak() {
        // The UID string is returned +1 and must be released (it leaked ~45 B
        // per call before; the local-mic readiness checks call it repeatedly).
        let id = CoreAudioDeviceCatalog.outputDevices().first { $0.uid == Self.blackHoleUID }!.id
        weak var probe: NSString?
        autoreleasepool {
            let uid = CoreAudioDeviceCatalog.uid(of: id).map { $0 as NSString }
            probe = uid
            #expect(probe != nil)
        }
        #expect(probe == nil)
    }
}

private func nominalSampleRate(_ device: AudioDeviceID) -> Double? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var value = 0.0
    var size = UInt32(MemoryLayout<Double>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
    return value
}

private func setNominalSampleRate(_ device: AudioDeviceID, _ rate: Double) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var value = rate
    return AudioObjectSetPropertyData(
        device, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &value
    ) == noErr
}
