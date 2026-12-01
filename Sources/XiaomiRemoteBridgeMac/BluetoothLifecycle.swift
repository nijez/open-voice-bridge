import Foundation

enum RC003NameMatcher {
    static func matches(_ rawName: String?) -> Bool {
        VoiceBridgeDeviceProfiles.xiaomiRC003.matchesBluetoothName(rawName)
    }
}

enum BluetoothLifecyclePhase: Equatable {
    case stopped
    case scanning(UInt64)
    case connecting(UInt64)
    case discovering(UInt64)
    case awaitingCapabilities(UInt64)
    case ready(UInt64)
    case disconnecting(UInt64)
    case waitingReconnect(UInt64)

    var generation: UInt64? {
        switch self {
        case .connecting(let value),
             .scanning(let value),
             .discovering(let value),
             .awaitingCapabilities(let value),
             .ready(let value),
             .disconnecting(let value),
             .waitingReconnect(let value):
            return value
        case .stopped:
            return nil
        }
    }

    func acceptsDidConnect(generation: UInt64) -> Bool {
        self == .connecting(generation)
    }

    func acceptsDidFailToConnect(generation: UInt64) -> Bool {
        self == .connecting(generation) || self == .disconnecting(generation)
    }

    func acceptsInitializationCallback(generation: UInt64) -> Bool {
        self == .discovering(generation)
    }

    /// Device Information and ATVV are discovered in parallel. ATVV may advance
    /// first, so model callbacks remain valid while capabilities are pending, but
    /// never after ready or teardown.
    func acceptsModelDiscovery(generation: UInt64) -> Bool {
        self == .discovering(generation) || self == .awaitingCapabilities(generation)
    }

    func acceptsModelValue(generation: UInt64) -> Bool {
        acceptsModelDiscovery(generation: generation)
    }

    func acceptsNotificationUpdate(generation: UInt64) -> Bool {
        switch self {
        case .discovering(generation),
             .awaitingCapabilities(generation),
             .ready(generation):
            return true
        default:
            return false
        }
    }

    func acceptsCapabilities(generation: UInt64) -> Bool {
        self == .awaitingCapabilities(generation)
    }

    func acceptsProtocolData(generation: UInt64) -> Bool {
        self == .ready(generation)
    }

    func acceptsDisconnect(generation: UInt64) -> Bool {
        switch self {
        case .discovering(generation),
             .awaitingCapabilities(generation),
             .ready(generation),
             .disconnecting(generation):
            return true
        default:
            return false
        }
    }
}

struct XiaomiModelConfirmationGate: Equatable {
    private(set) var modelNumber: String?
    private(set) var variant: XiaomiRemoteVariant?

    var isConfirmed: Bool { modelNumber != nil && variant != nil }

    mutating func accept(_ rawModelNumber: String) -> XiaomiRemoteVariant? {
        guard !isConfirmed,
              let detected = XiaomiRemoteVariant.detected(fromModelNumber: rawModelNumber)
        else { return nil }
        modelNumber = rawModelNumber
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
            .uppercased()
        variant = detected
        return detected
    }

    mutating func reset() {
        modelNumber = nil
        variant = nil
    }
}

enum ATVVSessionGate {
    static func canOpenMicrophone(
        phase: BluetoothLifecyclePhase,
        generation: UInt64,
        capabilitiesConfirmed: Bool,
        sampleRate: Double
    ) -> Bool {
        phase.acceptsProtocolData(generation: generation) &&
            capabilitiesConfirmed &&
            ATVVProtocol.supportsAudio(sampleRate: sampleRate)
    }
}

enum BluetoothConnectFailureKind: Equatable {
    /// The remote dropped its bond but macOS still holds the old keys. Retrying
    /// can never succeed until the user forgets and re-pairs the remote.
    case pairingRemoved
    case transient
}

enum BluetoothConnectPolicy {
    /// CoreBluetooth never times out a pending `connect`. Bound it so a hung
    /// attempt (remote asleep, bond replaced while connecting) is retried with a
    /// fresh central instead of waiting forever.
    static let connectTimeout: TimeInterval = 20

    /// While scanning, how often to ask macOS whether it has already connected
    /// the remote itself (a bonded HID remote often reconnects to the system
    /// with directed advertising that a scan never reports).
    static let connectedPeripheralPollInterval: TimeInterval = 10

    /// After a timeout the bridge scans for this many poll intervals, then goes
    /// back to a direct connect on the saved identifier (which still catches a
    /// bonded remote that reconnects with directed advertising).
    static let scanPollsBeforeRetryingSaved = 3

    static let pairingRemovedPrefix = "配对已失效"
    static let pairingRemovedMessage =
        "配对已失效：请在系统设置 › 蓝牙中忘记该遥控器，再让遥控器进入配对模式（通常同时按住主页键和菜单键）重新配对"

    /// `CBError.peerRemovedPairingInformation`. Matched by domain/code so this
    /// policy stays free of CoreBluetooth and can run in the self-test.
    private static let coreBluetoothErrorDomain = "CBErrorDomain"
    private static let peerRemovedPairingInformationCode = 14

    static func classify(errorDomain: String?, code: Int?) -> BluetoothConnectFailureKind {
        guard errorDomain == coreBluetoothErrorDomain,
              code == peerRemovedPairingInformationCode
        else { return .transient }
        return .pairingRemoved
    }

    static func classify(_ error: Error?) -> BluetoothConnectFailureKind {
        guard let error else { return .transient }
        let nsError = error as NSError
        return classify(errorDomain: nsError.domain, code: nsError.code)
    }

    static func retryDelay(after kind: BluetoothConnectFailureKind) -> TimeInterval {
        switch kind {
        case .transient: return 3
        case .pairingRemoved: return 10
        }
    }

    /// Short label for the connection overview pill, or nil to keep the default.
    static func compactStatus(for connectionStatus: String) -> String? {
        connectionStatus.hasPrefix(pairingRemovedPrefix) ? "需重新配对" : nil
    }
}

/// Remembers that the bond was rejected across reconnect cycles, so the
/// "re-pair" warning is not overwritten by the next "connecting" attempt.
struct BluetoothPairingHealth: Equatable {
    private(set) var needsRepair = false

    mutating func record(_ kind: BluetoothConnectFailureKind) {
        if kind == .pairingRemoved { needsRepair = true }
    }

    /// Call once an encrypted operation (notification subscribe) succeeds: only
    /// that proves macOS and the remote still share a bond.
    mutating func markConnected() {
        needsRepair = false
    }
}

/// Alternates between a direct connect on the saved identifier and a scan, so a
/// stale identifier (e.g. after re-pairing) cannot trap the bridge, while a
/// sleeping bonded remote is still retried directly.
struct BluetoothDiscoveryPlan: Equatable {
    private var scanNext = false

    mutating func noteConnectTimeout() {
        scanNext = true
    }

    /// Whether this cycle may use the saved identifier. Consumes a pending scan.
    mutating func takeUseSavedIdentifier() -> Bool {
        if scanNext {
            scanNext = false
            return false
        }
        return true
    }
}
