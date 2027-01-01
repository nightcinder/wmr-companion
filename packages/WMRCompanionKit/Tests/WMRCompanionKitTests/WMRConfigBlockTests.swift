import XCTest
@testable import WMRCompanionKit

final class WMRConfigBlockTests: XCTestCase {
    func testCrc32StandardCheck() {
        let ascii123456789 = "123456789".data(using: .ascii)!
        XCTAssertEqual(crc32(ascii123456789), 0xCBF43926)
    }

    func testCursorEncoding() {
        let cursor = encodeConfigCursor(hand: .right, offset: 496)
        XCTAssertEqual(cursor.count, 5)
        XCTAssertEqual(cursor[0], 1) // right
        let offLE = UInt32(496).littleEndian
        let expectedBytes = withUnsafeBytes(of: offLE) { Array($0) }
        XCTAssertEqual(Array(cursor[1..<5]), expectedBytes)
    }

    func testWindowRoundTrip() {
        let dummyBlob = "Hello WMR Configuration Blob".data(using: .utf8)!
        let encoded = encodeConfigWindow(hand: .left, state: .ready, blob: dummyBlob, offset: 0)

        let parsed = parseConfigWindow(encoded)
        guard case .success(let win) = parsed else {
            XCTFail("Failed to parse config window")
            return
        }

        XCTAssertEqual(win.hand, .left)
        XCTAssertEqual(win.state, .ready)
        XCTAssertEqual(win.totalLen, UInt32(dummyBlob.count))
        XCTAssertEqual(win.offset, 0)
        XCTAssertEqual(win.crc32, crc32(dummyBlob))
        XCTAssertEqual(win.data, dummyBlob)
    }

    func testWindowTotalLengthBound() {
        let limit = WMRConstants.configMaxBlock
        let atLimitBlob = Data(count: limit)
        let atLimitWindow = encodeConfigWindow(
            hand: .left, state: .ready, blob: atLimitBlob, offset: 0)

        guard case .success(let win) = parseConfigWindow(atLimitWindow) else {
            XCTFail("Failed to parse a window at the block limit")
            return
        }
        XCTAssertEqual(win.totalLen, UInt32(limit))
        XCTAssertEqual(win.data.count, WMRConstants.configWindowMax)

        var overLimitWindow = atLimitWindow
        let overLimitLE = UInt32(limit + 1).littleEndian
        withUnsafeBytes(of: overLimitLE) {
            overLimitWindow.replaceSubrange(4..<8, with: $0)
        }
        guard case .failure(let overLimitError) = parseConfigWindow(overLimitWindow) else {
            XCTFail("Expected a window above the block limit to fail")
            return
        }
        XCTAssertEqual(overLimitError, .totalTooLarge)

        var hugeWindow = atLimitWindow
        let hugeLE = UInt32.max.littleEndian
        withUnsafeBytes(of: hugeLE) {
            hugeWindow.replaceSubrange(4..<8, with: $0)
        }
        guard case .failure(let hugeError) = parseConfigWindow(hugeWindow) else {
            XCTFail("Expected UInt32.max total length to fail")
            return
        }
        XCTAssertEqual(hugeError, .totalTooLarge)
    }
}
