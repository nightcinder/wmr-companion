import Foundation
import Combine

/// Telemetry record for one FF15 echo round trip.
public struct WMREchoLatencySample: Sendable {
    public let pingId: UInt16
    public let totalRoundTripTimeMs: Double
    public let netRoundTripTimeMs: Double
    public let espRxTimeUs: UInt64
    public let espTurnaroundUs: UInt32
    public let espQueueDepth: UInt16
    public let clientSendTimeNanos: UInt64
    public let clientRecvTimeNanos: UInt64

    public init(
        pingId: UInt16,
        totalRoundTripTimeMs: Double,
        netRoundTripTimeMs: Double,
        espRxTimeUs: UInt64,
        espTurnaroundUs: UInt32,
        espQueueDepth: UInt16,
        clientSendTimeNanos: UInt64,
        clientRecvTimeNanos: UInt64
    ) {
        self.pingId = pingId
        self.totalRoundTripTimeMs = totalRoundTripTimeMs
        self.netRoundTripTimeMs = netRoundTripTimeMs
        self.espRxTimeUs = espRxTimeUs
        self.espTurnaroundUs = espTurnaroundUs
        self.espQueueDepth = espQueueDepth
        self.clientSendTimeNanos = clientSendTimeNanos
        self.clientRecvTimeNanos = clientRecvTimeNanos
    }
}

/// Represents an active WMR Bridge session managing pipelines, echo testing, and decoded samples.
public final class WMRBridgeSession: @unchecked Sendable {
    public let bleManager: WMRBleCentralManager
    public let leftPipeline: WMRHandPipeline
    public let rightPipeline: WMRHandPipeline
    private let reassembler = WmrReassembler()

    private var cancellables = Set<AnyCancellable>()

    // Controller states
    public let leftStatePublisher = CurrentValueSubject<WMRControllerState, Never>(WMRControllerState(hand: .left))
    public let rightStatePublisher = CurrentValueSubject<WMRControllerState, Never>(WMRControllerState(hand: .right))

    // Reassembled raw FF11 frames
    public let completedFramePublisher = PassthroughSubject<WmrFrame, Never>()

    // Echo latency tracking
    private var nextPingId: UInt16 = 1
    private var pendingPings: [UInt16: UInt64] = [:] // pingId -> sendTimestampNanos
    public let echoLatencyPublisher = PassthroughSubject<WMREchoLatencySample, Never>()

    // Config block tracking
    public let configWindowPublisher = PassthroughSubject<ConfigWindow, Never>()
    public let configWindowErrorPublisher = PassthroughSubject<ConfigParseError, Never>()

    // FF16 firmware version and FF17 controller status
    public let firmwareVersionPublisher = PassthroughSubject<WMRFirmwareVersion, Never>()
    public let controllerStatusPublisher = PassthroughSubject<WMRControllerStatusV2, Never>()

    public init(
        bleManager: WMRBleCentralManager = WMRBleCentralManager(),
        leftPipeline: WMRHandPipeline? = nil,
        rightPipeline: WMRHandPipeline? = nil
    ) {
        self.bleManager = bleManager
        self.leftPipeline = leftPipeline ?? WMRHandPipeline(hand: .left)
        self.rightPipeline = rightPipeline ?? WMRHandPipeline(hand: .right)

        setupSubscriptions()
    }

    private func setupSubscriptions() {
        bleManager.notificationPublisher
            .sink { [weak self] notif in
                self?.handleNotification(notif)
            }
            .store(in: &cancellables)

        bleManager.statePublisher
            .sink { [weak self] state in
                if state == .disconnected {
                    self?.leftPipeline.reset()
                    self?.rightPipeline.reset()
                    self?.pendingPings.removeAll()
                    self?.leftStatePublisher.send(WMRControllerState(hand: .left, isConnected: false))
                    self?.rightStatePublisher.send(WMRControllerState(hand: .right, isConnected: false))
                }
            }
            .store(in: &cancellables)
    }

    private func handleNotification(_ notif: WMRRawNotification) {
        switch notif.characteristicUUID {
        case WMRConstants.streamCharUUID:
            // FF11 raw fragmented stream
            let result = reassembler.push(notif.data)
            if case .frameComplete(let frame) = result {
                completedFramePublisher.send(frame)
            }

        case WMRConstants.decodedCharUUID:
            // FF12 decoded record
            if case .success(let record) = parseDecodedRecord(notif.data) {
                dispatchRecord(record)
            }

        case WMRConstants.batchedCharUUID:
            // FF14 batched decoded records
            if case .success(let batch) = parseDecodedBatch(notif.data) {
                for record in batch {
                    dispatchRecord(record)
                }
            }

        case WMRConstants.echoCharUUID:
            // FF15 echo answer
            if case .success(let answer) = parseEchoAnswer(notif.data) {
                handleEchoAnswer(answer, arrivalNanos: notif.arrivalTimestampNanos)
            }

        case WMRConstants.configCharUUID:
            // FF13 config window. Publish rejections too so a pending fetch
            // fails promptly instead of waiting for a window that cannot pass
            // the parser.
            switch parseConfigWindow(notif.data) {
            case .success(let window):
                configWindowPublisher.send(window)
            case .failure(let error):
                configWindowErrorPublisher.send(error)
            }

        case WMRConstants.versionCharUUID:
            // FF16 firmware version (also delivered by an explicit read)
            firmwareVersionPublisher.send(
                WMRFirmwareVersion.parse(notif.data, features: bleManager.features)
            )

        case WMRConstants.controllerControlCharUUID:
            // FF17 status v2 (also delivered by an explicit read)
            if let status = WMRControllerStatusV2.parse(notif.data) {
                controllerStatusPublisher.send(status)
            }

        default:
            break
        }
    }

    private func dispatchRecord(_ record: DecodedRecord) {
        let pipeline = (record.hand == .left) ? leftPipeline : rightPipeline
        let state = pipeline.push(record: record)
        if record.hand == .left {
            leftStatePublisher.send(state)
        } else {
            rightStatePublisher.send(state)
        }
    }

    // MARK: - Firmware Version and Controller Control

    /// Reads FF16. The decoded value arrives on `firmwareVersionPublisher`.
    public func readFirmwareVersion() {
        bleManager.readFirmwareVersion()
    }

    /// Reads the FF17 status. The decoded value arrives on `controllerStatusPublisher`.
    public func readControllerStatus() {
        bleManager.readControllerStatus()
    }

    /// Encodes and writes an FF17 command. Throws for a hand-addressed command
    /// with no hand.
    public func sendControllerCommand(
        _ command: WMRControllerCommand,
        hand: WMRHand? = nil
    ) throws {
        let data = try encodeControllerCommand(command, hand: hand)
        bleManager.writeControllerCommand(data)
    }

    // MARK: - Echo Latency Testing

    /// Sends an FF15 ping and records client timestamp. Bounded to prevent memory leak.
    public func sendEchoPing() {
        let pingId = nextPingId
        nextPingId = (nextPingId == UInt16.max) ? 1 : (nextPingId + 1)

        let sendNanos = DispatchTime.now().uptimeNanoseconds

        // Bound pending pings map (prune if > 100 items)
        if pendingPings.count > 100 {
            let keysToRemove = pendingPings.keys.prefix(50)
            for k in keysToRemove {
                pendingPings.removeValue(forKey: k)
            }
        }
        pendingPings[pingId] = sendNanos

        let request = encodeEchoRequest(pingId: pingId)
        bleManager.sendEchoPing(data: request)
    }

    private func handleEchoAnswer(_ answer: EchoAnswer, arrivalNanos: UInt64) {
        guard let sendNanos = pendingPings.removeValue(forKey: answer.pingId) else { return }
        let totalRoundTripNanos = (arrivalNanos >= sendNanos) ? (arrivalNanos - sendNanos) : 0
        let totalRoundTripMs = Double(totalRoundTripNanos) / 1_000_000.0

        let turnaroundMs = Double(answer.turnaroundUs) / 1000.0
        let netRoundTripMs = max(0, totalRoundTripMs - turnaroundMs)

        let sample = WMREchoLatencySample(
            pingId: answer.pingId,
            totalRoundTripTimeMs: totalRoundTripMs,
            netRoundTripTimeMs: netRoundTripMs,
            espRxTimeUs: answer.rxTimeUs,
            espTurnaroundUs: answer.turnaroundUs,
            espQueueDepth: answer.queueDepth,
            clientSendTimeNanos: sendNanos,
            clientRecvTimeNanos: arrivalNanos
        )
        echoLatencyPublisher.send(sample)
    }
}
