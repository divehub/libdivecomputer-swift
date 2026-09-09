import Clibdivecomputer
import Foundation
@testable import LibDiveComputer
import XCTest

final class BLECustomStreamTests: XCTestCase {
    func testNotificationPacketsPreserveBoundariesAndAllowShortReads() {
        let stream = BLECustomStream(session: FakeBLEStreamSession(), readMode: .notificationPackets)
        stream.handleSetTimeout(milliseconds: 0)
        stream.receive(Data([1, 0, 0xAA, 0xC0]))
        stream.receive(Data([1, 0, 0xBB, 0xC0]))
        XCTAssertEqual(stream.availableByteCount, 8)
        let first = stream.handleRead(maximumByteCount: 256)
        XCTAssertEqual(first.status, DC_STATUS_SUCCESS)
        XCTAssertEqual(first.bytes, Data([1, 0, 0xAA, 0xC0]))
        XCTAssertEqual(stream.handleRead(maximumByteCount: 256).bytes, Data([1, 0, 0xBB, 0xC0]))
        XCTAssertEqual(stream.handleRead(maximumByteCount: 256).status, DC_STATUS_TIMEOUT)
    }

    func testOversizedPacketIsNotSilentlySplitAndPurgeClearsPackets() {
        let stream = BLECustomStream(session: FakeBLEStreamSession(), readMode: .notificationPackets)
        stream.handleSetTimeout(milliseconds: 0)
        stream.receive(Data([1, 2, 3]))
        XCTAssertEqual(stream.handleRead(maximumByteCount: 2).status, DC_STATUS_INVALIDARGS)
        XCTAssertEqual(stream.availableByteCount, 3)
        XCTAssertEqual(stream.handlePurge(direction: DC_DIRECTION_INPUT), DC_STATUS_SUCCESS)
        XCTAssertEqual(stream.availableByteCount, 0)
    }

    func testDisconnectAndCancellationWakeBlockedReads() async {
        for status: BLEStreamOperationStatus in [.noDevice, .cancelled] {
            let stream = BLECustomStream(session: FakeBLEStreamSession(), readMode: .notificationPackets)
            let done = expectation(description: "Read woke")
            DispatchQueue.global().async {
                XCTAssertEqual(stream.handleRead(maximumByteCount: 256).status, status.dcStatus)
                done.fulfill()
            }
            stream.finish(status: status)
            stream.receive(Data([1]))
            await fulfillment(of: [done], timeout: 1)
            XCTAssertEqual(stream.availableByteCount, 0)
            XCTAssertEqual(stream.handlePoll(timeoutMilliseconds: 0), status.dcStatus)
        }
    }

    func testPollAndReadUseBufferedDelegateBytes() {
        let session = FakeBLEStreamSession()
        let stream = BLECustomStream(session: session)

        XCTAssertEqual(stream.handlePoll(timeoutMilliseconds: 0), DC_STATUS_TIMEOUT)

        stream.receive(Data([0x10, 0x20]))

        XCTAssertEqual(stream.handlePoll(timeoutMilliseconds: 0), DC_STATUS_SUCCESS)
        XCTAssertEqual(stream.availableByteCount, 2)
        XCTAssertEqual(stream.handleSetTimeout(milliseconds: 0), DC_STATUS_SUCCESS)

        let read = stream.handleRead(maximumByteCount: 3)

        XCTAssertEqual(read.status, DC_STATUS_TIMEOUT)
        XCTAssertEqual(read.bytes, Data([0x10, 0x20]))
        XCTAssertEqual(stream.availableByteCount, 0)
    }

    func testTimeoutControlsReadBlockingMode() {
        let session = FakeBLEStreamSession()
        let stream = BLECustomStream(session: session)

        XCTAssertEqual(stream.handleSetTimeout(milliseconds: 0), DC_STATUS_SUCCESS)

        let read = stream.handleRead(maximumByteCount: 1)

        XCTAssertEqual(read.status, DC_STATUS_TIMEOUT)
        XCTAssertEqual(read.bytes, Data())
    }

    func testWriteDelegatesToSession() {
        let session = FakeBLEStreamSession()
        let stream = BLECustomStream(session: session)

        let result = stream.handleWrite(Data([0xA0, 0xB1]))

        XCTAssertEqual(result.status, .success)
        XCTAssertEqual(result.bytesWritten, 2)
        XCTAssertEqual(session.writes, [Data([0xA0, 0xB1])])
    }

    func testBLEIOCTLHandlesDeviceNameCharacteristicReadWriteAndUnsupportedAuth() {
        let session = FakeBLEStreamSession()
        session.deviceName = "Demo Perdix"
        let uuid = UUID(uuidString: "12345678-1234-5678-9ABC-DEF012345678")!
        session.characteristicReads[uuid] = Data([0xCA, 0xFE])
        let stream = BLECustomStream(session: session)

        var name = [UInt8](repeating: 0, count: 32)
        let nameStatus = name.withUnsafeMutableBytes {
            stream.handleIOCTL(request: UInt32(DC_IOCTL_BLE_GET_NAME), data: $0.baseAddress, size: $0.count)
        }

        XCTAssertEqual(nameStatus, DC_STATUS_SUCCESS)
        XCTAssertEqual(String(cString: name), "Demo Perdix")

        var readPayload = ioctlPayload(uuid: uuid, payloadCapacity: 2)
        let readStatus = readPayload.withUnsafeMutableBytes {
            stream.handleIOCTL(request: UInt32(DC_IOCTL_BLE_CHARACTERISTIC_READ), data: $0.baseAddress, size: $0.count)
        }

        XCTAssertEqual(readStatus, DC_STATUS_SUCCESS)
        XCTAssertEqual(readPayload.suffix(2), [0xCA, 0xFE])

        var writePayload = ioctlPayload(uuid: uuid, payload: Data([0xBE, 0xEF]))
        let writeStatus = writePayload.withUnsafeMutableBytes {
            stream.handleIOCTL(request: UInt32(DC_IOCTL_BLE_CHARACTERISTIC_WRITE), data: $0.baseAddress, size: $0.count)
        }

        XCTAssertEqual(writeStatus, DC_STATUS_SUCCESS)
        XCTAssertEqual(session.characteristicWrites[uuid], [Data([0xBE, 0xEF])])

        var auth = [UInt8](repeating: 0, count: 8)
        let authStatus = auth.withUnsafeMutableBytes {
            stream.handleIOCTL(request: UInt32(DC_IOCTL_BLE_GET_PINCODE), data: $0.baseAddress, size: $0.count)
        }

        XCTAssertEqual(authStatus, DC_STATUS_UNSUPPORTED)
    }

    func testOpenCreatesBLECustomIOStreamAndCloseReleasesSession() {
        let session = FakeBLEStreamSession()
        let stream = BLECustomStream(session: session)

        let opened = stream.open(context: nil)

        XCTAssertEqual(opened.status, DC_STATUS_SUCCESS)
        XCTAssertNotNil(opened.iostream)
        XCTAssertEqual(stream.open(context: nil).status, DC_STATUS_INVALIDARGS)
        XCTAssertEqual(dc_iostream_get_transport(opened.iostream), DC_TRANSPORT_BLE)
        XCTAssertEqual(dc_iostream_close(opened.iostream), DC_STATUS_SUCCESS)
        XCTAssertTrue(session.isClosed)
    }
}

private final class FakeBLEStreamSession: BLEStreamSession {
    var deviceName: String?
    var writes: [Data] = []
    var characteristicReads: [UUID: Data] = [:]
    var characteristicWrites: [UUID: [Data]] = [:]
    var isClosed = false

    func write(_ data: Data, timeoutMilliseconds: Int) -> BLEStreamWriteResult {
        writes.append(data)
        return BLEStreamWriteResult(status: .success, bytesWritten: data.count)
    }

    func readCharacteristic(uuid: UUID, maximumLength: Int, timeoutMilliseconds: Int) -> BLEStreamCharacteristicReadResult {
        guard let data = characteristicReads[uuid] else {
            return BLEStreamCharacteristicReadResult(status: .unsupported, data: Data())
        }
        return BLEStreamCharacteristicReadResult(status: .success, data: data)
    }

    func writeCharacteristic(uuid: UUID, data: Data, timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        characteristicWrites[uuid, default: []].append(data)
        return .success
    }

    func close() {
        isClosed = true
    }
}

private func ioctlPayload(uuid: UUID, payloadCapacity: Int) -> [UInt8] {
    var bytes = uuidBytes(uuid)
    bytes.append(contentsOf: repeatElement(0, count: payloadCapacity))
    return bytes
}

private func ioctlPayload(uuid: UUID, payload: Data) -> [UInt8] {
    var bytes = uuidBytes(uuid)
    bytes.append(contentsOf: payload)
    return bytes
}

private func uuidBytes(_ uuid: UUID) -> [UInt8] {
    withUnsafeBytes(of: uuid.uuid) { Array($0) }
}
