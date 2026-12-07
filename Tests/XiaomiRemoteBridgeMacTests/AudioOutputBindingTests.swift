import Testing
@testable import XiaomiRemoteBridgeMac

@Suite("Output binding health")
struct AudioOutputBindingTests {
    private let requested = "BlackHole2ch_UID"

    @Test func runningEngineBoundToTheRequestedDeviceIsHealthy() {
        #expect(AudioOutputBinding.isHealthy(
            engineRunning: true,
            requestedUID: requested,
            boundUID: requested
        ))
    }

    /// The outage this rule exists for: after a CoreAudio restart the engine still
    /// reports that it runs, while its audio unit sits on a device ID that now names
    /// something else. Buffers are accepted and nothing reaches the user's device.
    @Test func runningEngineOnAnotherDeviceIsNotHealthy() {
        #expect(!AudioOutputBinding.isHealthy(
            engineRunning: true,
            requestedUID: requested,
            boundUID: "SomeOtherDevice_UID"
        ))
    }

    @Test func runningEngineWhoseBindingCannotBeReadIsNotHealthy() {
        #expect(!AudioOutputBinding.isHealthy(
            engineRunning: true,
            requestedUID: requested,
            boundUID: nil
        ))
    }

    @Test func stoppedEngineIsNotHealthyEvenWhenTheBindingStillMatches() {
        #expect(!AudioOutputBinding.isHealthy(
            engineRunning: false,
            requestedUID: requested,
            boundUID: requested
        ))
    }

    @Test func noRequestedDeviceIsNeverHealthy() {
        #expect(!AudioOutputBinding.isHealthy(engineRunning: true, requestedUID: "", boundUID: ""))
        #expect(!AudioOutputBinding.isHealthy(engineRunning: true, requestedUID: "", boundUID: requested))
    }
}
