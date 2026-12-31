import Foundation
import Combine

private typealias ConfigWindowEvent = Result<ConfigWindow, ConfigParseError>

/// High-level client interface for the iOS companion application framework.
public final class WMRCompanionClient: @unchecked Sendable {
    public static let shared = WMRCompanionClient()

    public let session: WMRBridgeSession
    private var cancellables = Set<AnyCancellable>()

    @Published public private(set) var discoveredBridges: [WMRDiscoveredBridge] = []

    public init(session: WMRBridgeSession = WMRBridgeSession()) {
        self.session = session

        session.bleManager.discoveredBridgesPublisher
            .sink { [weak self] bridge in
                guard let self = self else { return }
                if !self.discoveredBridges.contains(where: { $0.id == bridge.id }) {
                    self.discoveredBridges.append(bridge)
                }
            }
            .store(in: &cancellables)
    }

    public var connectionStatePublisher: AnyPublisher<WMRConnectionState, Never> {
        session.bleManager.statePublisher.eraseToAnyPublisher()
    }

    /// Bridges discovered since `startScanning()`, as the full current list.
    public var discoveredBridgesPublisher: AnyPublisher<[WMRDiscoveredBridge], Never> {
        $discoveredBridges.eraseToAnyPublisher()
    }

    public var leftControllerPublisher: AnyPublisher<WMRControllerState, Never> {
        session.leftStatePublisher.eraseToAnyPublisher()
    }

    public var rightControllerPublisher: AnyPublisher<WMRControllerState, Never> {
        session.rightStatePublisher.eraseToAnyPublisher()
    }

    public var echoLatencyPublisher: AnyPublisher<WMREchoLatencySample, Never> {
        session.echoLatencyPublisher.eraseToAnyPublisher()
    }

    public var streamErrorPublisher: AnyPublisher<String, Never> {
        session.bleManager.streamErrorPublisher.eraseToAnyPublisher()
    }

    /// The FF11-FF17 feature matrix discovered from the connected bridge.
    public var bridgeFeatures: WMRBridgeFeatures {
        session.bleManager.features
    }

    /// Decoded FF16 firmware version, delivered after connect and on an explicit read.
    public var firmwareVersionPublisher: AnyPublisher<WMRFirmwareVersion, Never> {
        session.firmwareVersionPublisher.eraseToAnyPublisher()
    }

    /// Decoded FF17 status v2, delivered after connect, on an explicit read and on notifications.
    public var controllerStatusPublisher: AnyPublisher<WMRControllerStatusV2, Never> {
        session.controllerStatusPublisher.eraseToAnyPublisher()
    }

    public func startScanning() {
        discoveredBridges.removeAll()
        session.bleManager.startScanning()
    }

    public func stopScanning() {
        session.bleManager.stopScanning()
    }

    public func connect(to bridge: WMRDiscoveredBridge) {
        session.bleManager.connect(to: bridge)
    }

    public func disconnect() {
        session.bleManager.disconnect()
    }

    public func setStreamMode(_ mode: WMRStreamMode) {
        session.bleManager.setStreamMode(mode)
    }

    public func sendEchoPing() {
        session.sendEchoPing()
    }

    /// Reads FF16 and publishes the decoded value on `firmwareVersionPublisher`.
    public func readFirmwareVersion() {
        session.readFirmwareVersion()
    }

    /// Reads the FF17 status and publishes it on `controllerStatusPublisher`.
    public func readControllerStatus() {
        session.readControllerStatus()
    }

    /// Encodes and writes an FF17 command. Throws for a hand-addressed command
    /// with no hand.
    public func sendControllerCommand(
        _ command: WMRControllerCommand,
        hand: WMRHand? = nil
    ) throws {
        try session.sendControllerCommand(command, hand: hand)
    }

    /// Reads controller config block over FF13 for specified hand and de-obfuscates with key.
    /// Implements bounded retries, subscription-first sequencing, and strict window validation.
    public func fetchCalibration(
        hand: WMRHand,
        monadoKey: Data,
        timeoutSeconds: TimeInterval = 10.0
    ) async throws -> ControllerCalibration {
        // Step 1: Write initial cursor
        let initialCursor = encodeConfigCursor(hand: hand, offset: 0)
        session.bleManager.writeConfigCursor(data: initialCursor)
        session.bleManager.readConfigWindow()

        let deadline = Date().addingTimeInterval(timeoutSeconds)

        return try await withThrowingTaskGroup(of: ControllerCalibration.self) { group in
            group.addTask {
                // Windows and parse rejections share one stream so an invalid
                // window fails this call promptly instead of being dropped by
                // the session.
                let events = Publishers.Merge(
                    self.session.configWindowPublisher.map { ConfigWindowEvent.success($0) },
                    self.session.configWindowErrorPublisher.map { ConfigWindowEvent.failure($0) }
                ).eraseToAnyPublisher()
                return try await self.consumeConfigWindows(
                    events.values,
                    hand: hand,
                    monadoKey: monadoKey
                )
            }
            group.addTask {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    try await Task.sleep(nanoseconds: UInt64(min(remaining, 86_400) * 1_000_000_000))
                }
                throw ConfigDecodeError.jsonParseError("Timeout waiting for controller calibration")
            }

            guard let calibration = try await group.next() else {
                throw ConfigDecodeError.jsonParseError("Timeout waiting for controller calibration")
            }
            group.cancelAll()
            return calibration
        }
    }

    private func consumeConfigWindows(
        _ windowStream: AsyncPublisher<AnyPublisher<ConfigWindowEvent, Never>>,
        hand: WMRHand,
        monadoKey: Data
    ) async throws -> ControllerCalibration {
        var cursorOffset: UInt32 = 0
        var accumulatedBlob = Data()
        var expectedTotal: UInt32 = 0
        var expectedCrc: UInt32 = 0
        var attempts = 0
        let maxAttempts = 20

        for await event in windowStream {
            let window: ConfigWindow
            switch event {
            case .failure(let error):
                throw ConfigDecodeError.jsonParseError(configWindowErrorMessage(error))
            case .success(let value):
                window = value
            }

            guard window.hand == hand else { continue }

            switch window.state {
            case .ready:
                if accumulatedBlob.isEmpty {
                    expectedTotal = window.totalLen
                    expectedCrc = window.crc32
                    guard expectedTotal > WMRConstants.configSkipBytes else {
                        throw ConfigDecodeError.blockTooShort
                    }
                    guard expectedTotal <= UInt32(WMRConstants.configMaxBlock) else {
                        throw ConfigDecodeError.jsonParseError("Config block exceeds maximum size")
                    }
                } else {
                    guard window.totalLen == expectedTotal, window.crc32 == expectedCrc else {
                        throw ConfigDecodeError.jsonParseError("Config block metadata changed mid-stream")
                    }
                }

                guard window.offset == cursorOffset else {
                    throw ConfigDecodeError.jsonParseError("Window offset mismatch: expected \(cursorOffset), got \(window.offset)")
                }

                let remaining = expectedTotal - window.offset
                let expectedWindow = min(remaining, UInt32(WMRConstants.configWindowMax))
                guard UInt32(window.data.count) == expectedWindow else {
                    throw ConfigDecodeError.jsonParseError(
                        "Window length mismatch: expected \(expectedWindow), got \(window.data.count)")
                }

                accumulatedBlob.append(window.data)
                cursorOffset += UInt32(window.data.count)

                if cursorOffset >= expectedTotal {
                    // All chunks received
                    break
                }

                // Request next window
                let nextCursor = encodeConfigCursor(hand: hand, offset: cursorOffset)
                session.bleManager.writeConfigCursor(data: nextCursor)
                session.bleManager.readConfigWindow()

            case .failed:
                throw ConfigDecodeError.jsonParseError("Controller reports config state failed")

            case .reading, .notRead:
                attempts += 1
                if attempts > maxAttempts {
                    throw ConfigDecodeError.jsonParseError("Exceeded maximum read attempts waiting for config ready")
                }
                try await Task.sleep(nanoseconds: 50_000_000) // 50ms wait
                session.bleManager.writeConfigCursor(data: encodeConfigCursor(hand: hand, offset: cursorOffset))
                session.bleManager.readConfigWindow()
            }

            if expectedTotal > 0 && cursorOffset >= expectedTotal {
                break
            }
        }

        // Verify CRC-32
        let computedCrc = crc32(accumulatedBlob)
        guard computedCrc == expectedCrc else {
            throw ConfigDecodeError.jsonParseError("CRC-32 mismatch: expected \(expectedCrc), got \(computedCrc)")
        }

        // De-obfuscate with Monado key table
        switch deobfuscateConfig(blob: accumulatedBlob, key: monadoKey) {
        case .success(let jsonString):
            switch parseControllerCalibration(jsonString: jsonString) {
            case .success(let calibration):
                // Configure calibration on pipeline
                let pipeline = (hand == .left) ? session.leftPipeline : session.rightPipeline
                pipeline.imuCalibration = WMRImuCalibration(calibration: calibration)
                return calibration
            case .failure(let err):
                throw err
            }
        case .failure(let err):
            throw err
        }
    }

    private func configWindowErrorMessage(_ error: ConfigParseError) -> String {
        switch error {
        case .tooShort:
            return "Config window too short"
        case .unknownVersion:
            return "Unknown config window version"
        case .unknownState:
            return "Unknown config state"
        case .badHand:
            return "Invalid config window hand"
        case .totalTooLarge:
            return "Config block exceeds maximum size"
        }
    }
}
