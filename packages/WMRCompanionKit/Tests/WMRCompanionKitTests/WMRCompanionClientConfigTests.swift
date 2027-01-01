import XCTest
import Combine
@testable import WMRCompanionKit

final class WMRCompanionClientConfigTests: XCTestCase {
    private func sendConfigWindow(_ data: Data, to session: WMRBridgeSession) {
        session.bleManager.notificationPublisher.send(
            WMRRawNotification(
                characteristicUUID: WMRConstants.configCharUUID,
                data: data,
                arrivalTimestampNanos: 0
            )
        )
    }

    private func assertJsonParseError(
        _ error: Error,
        contains expected: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard let decodeError = error as? ConfigDecodeError else {
            XCTFail("Expected ConfigDecodeError, got \(error)", file: file, line: line)
            return
        }
        guard case .jsonParseError(let message) = decodeError else {
            XCTFail("Expected jsonParseError, got \(decodeError)", file: file, line: line)
            return
        }
        XCTAssertTrue(
            message.contains(expected),
            "Error message '\(message)' should contain '\(expected)'",
            file: file,
            line: line
        )
    }

    func testFetchCalibrationFailsPromptlyOnOversizedWindow() async throws {
        let session = WMRBridgeSession()
        let client = WMRCompanionClient(session: session)
        let limit = WMRConstants.configMaxBlock
        var window = encodeConfigWindow(
            hand: .left,
            state: .ready,
            blob: Data(count: limit),
            offset: 0
        )
        let overLimit = UInt32(limit + 1).littleEndian
        withUnsafeBytes(of: overLimit) { bytes in
            window.replaceSubrange(4..<8, with: bytes)
        }

        let fetch = Task {
            try await client.fetchCalibration(
                hand: .left,
                monadoKey: Data(repeating: 0x5A, count: WMRConstants.configKeySize),
                timeoutSeconds: 5.0
            )
        }
        defer { fetch.cancel() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let start = Date()
        sendConfigWindow(window, to: session)
        do {
            _ = try await fetch.value
            XCTFail("Expected an oversized config window to fail the fetch")
        } catch {
            assertJsonParseError(error, contains: "maximum size")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }

    func testFetchCalibrationTimesOutWithoutWindow() async throws {
        let session = WMRBridgeSession()
        let client = WMRCompanionClient(session: session)

        let start = Date()
        do {
            _ = try await client.fetchCalibration(
                hand: .left,
                monadoKey: Data(repeating: 0x5A, count: WMRConstants.configKeySize),
                timeoutSeconds: 0.2
            )
            XCTFail("Expected fetchCalibration to time out without a window")
        } catch {
            assertJsonParseError(error, contains: "Timeout")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.15)
        XCTAssertLessThan(elapsed, 3.0)
    }

    func testFetchCalibrationRejectsTruncatedWindow() async throws {
        let session = WMRBridgeSession()
        let client = WMRCompanionClient(session: session)
        var window = encodeConfigWindow(
            hand: .left,
            state: .ready,
            blob: Data(count: 100),
            offset: 0
        )
        window.removeLast()

        let fetch = Task {
            try await client.fetchCalibration(
                hand: .left,
                monadoKey: Data(repeating: 0x5A, count: WMRConstants.configKeySize),
                timeoutSeconds: 5.0
            )
        }
        defer { fetch.cancel() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let start = Date()
        sendConfigWindow(window, to: session)
        do {
            _ = try await fetch.value
            XCTFail("Expected a truncated config window to fail the fetch")
        } catch {
            assertJsonParseError(error, contains: "Window length mismatch")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }
}
