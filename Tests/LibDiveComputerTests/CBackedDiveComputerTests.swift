import XCTest
@testable import LibDiveComputer

final class CBackedDiveComputerTests: XCTestCase {
    func testCloseDrainsQueuedShutdownBeforeClosingStream() async throws {
        let session = ScriptedShearwaterSession(fixture: try .bundledTeric())
        session.queueShutdown = true
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Petrel 2"), stream: stream)
        _ = try await device.download()
        await device.close()
        await device.close()
        XCTAssertEqual(session.shutdownCommands, [Data([0x2E, 0x90, 0x20, 0x00])])
        XCTAssertEqual(session.shutdownEvents, ["queued", "drained", "closed"])
        XCTAssertEqual(session.pendingShutdown, false)
        XCTAssertEqual(session.closeCount, 1)
    }

    func testCDriverDownloadsAndParsesFixtureThroughBLECallbacks() async throws {
        let fixture = try DummyDiveFixture.bundledTeric()
        let session = ScriptedShearwaterSession(fixture: fixture)
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Petrel 2"), stream: stream)
        let result = try await device.download(options: .init(limit: 1))
        XCTAssertEqual(result.deviceInfo?.serial, 0x1234ABCD)
        XCTAssertEqual(result.deviceInfo?.model, 8)
        XCTAssertEqual(result.dives.count, 1)
        XCTAssertTrue(result.limitReached)
        XCTAssertEqual(result.dives.first?.rawData, fixture.rawData)
        XCTAssertEqual(result.dives.first?.fingerprint, fixture.fingerprint)
        XCTAssertEqual(result.dives.first?.samples.count, 557)
        XCTAssertEqual(result.dives.first?.mode, .openCircuit)
        // C checks the fingerprint against the manifest, before requesting dive data.
        let incremental = try await device.download(options: .init(fingerprint: fixture.fingerprint))
        XCTAssertTrue(incremental.dives.isEmpty)
        XCTAssertEqual(session.diveRequests, 1)
        // Each download resets the C fingerprint, including an empty fingerprint.
        let repeated = try await device.download()
        XCTAssertEqual(repeated.dives.count, 1)
        XCTAssertFalse(repeated.limitReached)
        await device.close()
        await device.close()
        XCTAssertEqual(session.closeCount, 1)
        XCTAssertTrue(session.unexpectedRequests.isEmpty, "\(session.unexpectedRequests)")
    }

    func testInvalidFingerprintAndProtocolErrorPropagateAndCleanUp() async throws {
        let session = ScriptedShearwaterSession(fixture: try .bundledTeric())
        session.corruptReply = true
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Teric"), stream: stream)
        do { _ = try await device.download(options: .init(fingerprint: Data([1]))); XCTFail("Invalid fingerprint accepted") } catch {}
        do { _ = try await device.download(); XCTFail("Corrupt packet accepted") } catch {
            XCTAssertTrue(error.localizedDescription.contains("protocol error"), "\(error)")
        }
        await device.close()
        XCTAssertEqual(session.closeCount, 1)
    }

    func testParserFailureInsideCDownloadCallbackIsThrown() async throws {
        let fixture = DummyDiveFixture(rawData: Data(repeating: 0, count: 80), fingerprint: Data([1, 2, 3, 4]))
        let session = ScriptedShearwaterSession(fixture: fixture)
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Teric"), stream: stream)
        do { _ = try await device.download(); XCTFail("Parser failure was swallowed by C callback") } catch {
            XCTAssertTrue(error.localizedDescription.contains("invalid data"), "\(error)")
        }
        await device.close()
        XCTAssertEqual(session.closeCount, 1)
    }

    func testOpenFailureClosesOwnedStream() async throws {
        let session = ScriptedShearwaterSession(fixture: try .bundledTeric())
        let stream = BLECustomStream(session: session)
        do {
            _ = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Predator"), stream: stream)
            XCTFail("Non-BLE device was accepted")
        } catch {}
        XCTAssertEqual(session.closeCount, 1)
    }

    func testCloseInterruptsTransferAndConcurrentDownloadIsRejected() async throws {
        let session = ScriptedShearwaterSession(fixture: try .bundledTeric())
        let requested = expectation(description: "Pending C read")
        session.onFirstRequest = { requested.fulfill() }
        session.dropReplies = true
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Teric"), stream: stream)
        let pending = Task { try await device.download() }
        await fulfillment(of: [requested], timeout: 2)
        do { _ = try await device.download(); XCTFail("Concurrent transfer was accepted") } catch {
            XCTAssertTrue(error.localizedDescription.contains("already running"), "\(error)")
        }
        await device.close()
        do { _ = try await pending.value; XCTFail("Close should cancel pending transfer") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(session.closeCount, 1)
        XCTAssertEqual(session.drainCount, 0)
    }

    func testTaskCancellationInterruptsCRead() async throws {
        let session = ScriptedShearwaterSession(fixture: try .bundledTeric())
        let requested = expectation(description: "C requested data")
        session.onFirstRequest = { requested.fulfill() }
        session.dropReplies = true
        let stream = BLECustomStream(session: session, readMode: .notificationPackets)
        session.stream = stream
        let device = try await CBackedDiveComputer.open(descriptor: .shearwater(product: "Teric"), stream: stream)
        let task = Task { try await device.download() }
        await fulfillment(of: [requested], timeout: 2)
        let start = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        await device.close()
    }
}

/// Test-only BLE peripheral script. Replies are encoded at the protocol boundary
/// so real C framing, manifest download, decompression, parser and callbacks run.
private final class ScriptedShearwaterSession: BLEStreamSession {
    let deviceName: String? = "Scripted Teric"
    weak var stream: BLECustomStream?
    var corruptReply = false
    var dropReplies = false
    var queueShutdown = false
    private(set) var pendingShutdown = false
    private(set) var shutdownCommands: [Data] = []
    private(set) var shutdownEvents: [String] = []
    var onFirstRequest: (() -> Void)?
    private(set) var diveRequests = 0
    private(set) var closeCount = 0
    private(set) var drainCount = 0
    private(set) var unexpectedRequests: [String] = []
    private let fixture: DummyDiveFixture
    private var transfer: [UInt8] = []
    private var transferOffset = 0
    private var requestBytes: [UInt8] = []

    init(fixture: DummyDiveFixture) { self.fixture = fixture }

    func write(_ data: Data, timeoutMilliseconds: Int) -> BLEStreamWriteResult {
        // The C driver supplies the BLE frame header before SLIP bytes.
        requestBytes.append(contentsOf: data.dropFirst(2))
        guard requestBytes.last == 0xC0 else { return .init(status: .success, bytesWritten: data.count) }
        var decoded: [UInt8] = [], escaped = false
        for byte in requestBytes.dropLast() {
            if byte == 0xDB { escaped = true; continue }
            decoded.append(escaped ? (byte == 0xDC ? 0xC0 : 0xDB) : byte)
            escaped = false
        }
        requestBytes.removeAll()
        let request = Array(decoded.dropFirst(4))
        if request.first == 0x2E {
            shutdownCommands.append(Data(request))
            if queueShutdown {
                pendingShutdown = true
                shutdownEvents.append("queued")
            }
            return .init(status: .success, bytesWritten: data.count)
        }
        onFirstRequest?(); onFirstRequest = nil
        if dropReplies { return .init(status: .success, bytesWritten: data.count) }
        if corruptReply { stream?.receive(Data([1, 0, 0, 0xC0])); return .init(status: .success, bytesWritten: data.count) }
        let response: [UInt8]
        if request.first == 0x22, request.count == 3 {
            let payload: [UInt8]
            switch (request[1], request[2]) {
            case (0x80, 0x10): payload = Array("1234ABCD".utf8)
            case (0x80, 0x11): payload = Array("100".utf8)
            case (0x80, 0x60): payload = [8] // Current upstream reads the Teric model directly.
            case (0x80, 0x21): payload = [0, 0x80, 0, 0, 0, 0, 0, 0, 0]
            default: payload = []; unexpectedRequests.append(Data(request).hexString)
            }
            response = [0x62, request[1], request[2]] + payload
        } else if request.first == 0x35 {
            transferOffset = 0
            if request[1] == 0 {
                transfer = [UInt8](repeating: 0, count: 0x600)
                transfer[0] = 0xA5; transfer[1] = 0xC4
                transfer.replaceSubrange(4..<8, with: fixture.fingerprint)
            } else {
                diveRequests += 1
                transfer = Self.compressed(fixture.rawData)
            }
            response = [0x75, 0x10, 0xFE]
        } else if request.first == 0x36 {
            // 252 bytes is a multiple of 9; each compressed block must contain
            // complete 9-bit symbols. The final block includes the end symbol.
            let end = min(transferOffset + 252, transfer.count)
            response = [0x76, request[1]] + transfer[transferOffset..<end]
            transferOffset = end
        } else if request.first == 0x37 { response = [0x77, 0] }
        else { unexpectedRequests.append(Data(request).hexString); return .init(status: .protocolError, bytesWritten: 0) }
        reply(response)
        return .init(status: .success, bytesWritten: data.count)
    }

    private func reply(_ payload: [UInt8]) {
        let packet: [UInt8] = [1, 0xFF, UInt8(payload.count + 1), 0] + payload
        var encoded: [UInt8] = []
        for byte in packet {
            if byte == 0xC0 { encoded += [0xDB, 0xDC] }
            else if byte == 0xDB { encoded += [0xDB, 0xDD] }
            else { encoded.append(byte) }
        }
        encoded.append(0xC0)
        let count = (encoded.count + 29) / 30
        for offset in stride(from: 0, to: encoded.count, by: 30) {
            stream?.receive(Data([UInt8(count), UInt8(offset / 30)] + encoded[offset..<min(offset + 30, encoded.count)]))
        }
    }

    private static func compressed(_ data: Data) -> [UInt8] {
        let bytes = Array(data)
        var symbols = bytes.indices.map { UInt16(bytes[$0] ^ ($0 >= 32 ? bytes[$0 - 32] : 0)) | 0x100 }
        symbols.append(0) // RLE end marker
        while symbols.count % 8 != 0 { symbols.append(0) }
        var result: [UInt8] = [], accumulator: UInt32 = 0, bitCount = 0
        for symbol in symbols {
            accumulator = (accumulator << 9) | UInt32(symbol)
            bitCount += 9
            while bitCount >= 8 {
                bitCount -= 8
                result.append(UInt8(truncatingIfNeeded: accumulator >> bitCount))
            }
        }
        return result
    }

    func readCharacteristic(uuid: UUID, maximumLength: Int, timeoutMilliseconds: Int) -> BLEStreamCharacteristicReadResult { .init(status: .unsupported, data: Data()) }
    func writeCharacteristic(uuid: UUID, data: Data, timeoutMilliseconds: Int) -> BLEStreamOperationStatus { .unsupported }
    func finishPendingWrites(timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        drainCount += 1
        if pendingShutdown {
            pendingShutdown = false
            shutdownEvents.append("drained")
        }
        return .success
    }
    func close() {
        closeCount += 1
        if queueShutdown { shutdownEvents.append(pendingShutdown ? "discarded" : "closed") }
    }
}
