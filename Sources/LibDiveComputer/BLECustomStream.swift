import Clibdivecomputer
import Foundation

let DC_IOCTL_BLE_GET_NAME: UInt32 = 0x4000_6200
let DC_IOCTL_BLE_GET_PINCODE: UInt32 = 0x4000_6201
let DC_IOCTL_BLE_GET_ACCESSCODE: UInt32 = 0x4000_6202
let DC_IOCTL_BLE_SET_ACCESSCODE: UInt32 = 0x8000_6202
let DC_IOCTL_BLE_CHARACTERISTIC_READ: UInt32 = 0x4000_6203
let DC_IOCTL_BLE_CHARACTERISTIC_WRITE: UInt32 = 0x8000_6203

enum BLEStreamOperationStatus: Equatable, Sendable {
    case success
    case timeout
    case unsupported
    case invalidArguments
    case noDevice
    case noAccess
    case io
    case protocolError
    case dataFormat
    case cancelled

    var dcStatus: dc_status_t {
        switch self {
        case .success:
            return DC_STATUS_SUCCESS
        case .timeout:
            return DC_STATUS_TIMEOUT
        case .unsupported:
            return DC_STATUS_UNSUPPORTED
        case .invalidArguments:
            return DC_STATUS_INVALIDARGS
        case .noDevice:
            return DC_STATUS_NODEVICE
        case .noAccess:
            return DC_STATUS_NOACCESS
        case .io:
            return DC_STATUS_IO
        case .protocolError:
            return DC_STATUS_PROTOCOL
        case .dataFormat:
            return DC_STATUS_DATAFORMAT
        case .cancelled:
            return DC_STATUS_CANCELLED
        }
    }
}

struct BLEStreamWriteResult: Equatable, Sendable {
    var status: BLEStreamOperationStatus
    var bytesWritten: Int

    init(status: BLEStreamOperationStatus, bytesWritten: Int) {
        self.status = status
        self.bytesWritten = bytesWritten
    }
}

struct BLEStreamCharacteristicReadResult: Equatable, Sendable {
    var status: BLEStreamOperationStatus
    var data: Data

    init(status: BLEStreamOperationStatus, data: Data) {
        self.status = status
        self.data = data
    }
}

protocol BLEStreamSession: AnyObject {
    var deviceName: String? { get }

    func write(_ data: Data, timeoutMilliseconds: Int) -> BLEStreamWriteResult
    func readCharacteristic(uuid: UUID, maximumLength: Int, timeoutMilliseconds: Int) -> BLEStreamCharacteristicReadResult
    func writeCharacteristic(uuid: UUID, data: Data, timeoutMilliseconds: Int) -> BLEStreamOperationStatus
    func finishPendingWrites(timeoutMilliseconds: Int) -> BLEStreamOperationStatus
    func close()
}

extension BLEStreamSession {
    // Synchronous/in-memory sessions have nothing queued after write returns.
    func finishPendingWrites(timeoutMilliseconds: Int) -> BLEStreamOperationStatus { .success }
}

struct BLECustomStreamOpenResult {
    var status: dc_status_t
    var iostream: OpaquePointer?

    init(status: dc_status_t, iostream: OpaquePointer?) {
        self.status = status
        self.iostream = iostream
    }
}

struct BLECustomStreamReadResult: Equatable {
    var status: dc_status_t
    var bytes: Data

    init(status: dc_status_t, bytes: Data) {
        self.status = status
        self.bytes = bytes
    }
}

/// Byte streams remain available for callers that need exact-length reads.
/// Shearwater BLE requires notification boundaries to be preserved.
enum BLEStreamReadMode: Sendable {
    case byteStream
    case notificationPackets
}

final class BLECustomStream: @unchecked Sendable {
    private let session: BLEStreamSession
    private let condition = NSCondition()
    private var inboundBuffer = Data()
    private var inboundPackets: [Data] = []
    private let readMode: BLEStreamReadMode
    private var terminalStatus: dc_status_t?
    private var readTimeoutMilliseconds = -1
    private var closed = false
    private var opened = false

    init(session: BLEStreamSession, readMode: BLEStreamReadMode = .byteStream) {
        self.session = session
        self.readMode = readMode
    }

    var availableByteCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return readMode == .notificationPackets ? inboundPackets.reduce(0) { $0 + $1.count } : inboundBuffer.count
    }

    func open(context: OpaquePointer?) -> BLECustomStreamOpenResult {
        condition.lock()
        guard !opened, !closed, terminalStatus == nil else {
            condition.unlock()
            return .init(status: DC_STATUS_INVALIDARGS, iostream: nil)
        }
        opened = true
        condition.unlock()
        var callbacks = Self.callbacks
        var iostream: OpaquePointer?
        let userdata = Unmanaged.passRetained(self).toOpaque()
        let status = dc_custom_open(&iostream, context, DC_TRANSPORT_BLE, &callbacks, userdata)
        if status != DC_STATUS_SUCCESS {
            Unmanaged<BLECustomStream>.fromOpaque(userdata).release()
        }
        return BLECustomStreamOpenResult(status: status, iostream: iostream)
    }

    func receive(_ data: Data) {
        guard !data.isEmpty else { return }

        condition.lock()
        guard !closed, terminalStatus == nil else { condition.unlock(); return }
        if readMode == .notificationPackets { inboundPackets.append(data) }
        else { inboundBuffer.append(data) }
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    func handleSetTimeout(milliseconds: Int32) -> dc_status_t {
        condition.lock()
        readTimeoutMilliseconds = Int(milliseconds)
        condition.unlock()
        return DC_STATUS_SUCCESS
    }

    func handlePoll(timeoutMilliseconds: Int32) -> dc_status_t {
        condition.lock()
        defer { condition.unlock() }
        let ready = waitForBytesLocked(minimumCount: 1, timeoutMilliseconds: Int(timeoutMilliseconds))
        return terminalStatus ?? (closed ? DC_STATUS_NODEVICE : (ready ? DC_STATUS_SUCCESS : DC_STATUS_TIMEOUT))
    }

    func handleRead(maximumByteCount: Int) -> BLECustomStreamReadResult {
        condition.lock()
        defer { condition.unlock() }
        guard maximumByteCount >= 0 else { return .init(status: DC_STATUS_INVALIDARGS, bytes: Data()) }
        if maximumByteCount == 0 { return .init(status: DC_STATUS_SUCCESS, bytes: Data()) }
        _ = waitForBytesLocked(minimumCount: readMode == .notificationPackets ? 1 : maximumByteCount,
            timeoutMilliseconds: readTimeoutMilliseconds)
        if let status = terminalStatus { return .init(status: status, bytes: Data()) }
        if closed { return .init(status: DC_STATUS_NODEVICE, bytes: Data()) }
        if readMode == .notificationPackets {
            guard let packet = inboundPackets.first else { return .init(status: DC_STATUS_TIMEOUT, bytes: Data()) }
            guard packet.count <= maximumByteCount else { return .init(status: DC_STATUS_INVALIDARGS, bytes: Data()) }
            inboundPackets.removeFirst()
            return .init(status: DC_STATUS_SUCCESS, bytes: packet)
        }
        let count = min(maximumByteCount, inboundBuffer.count)
        let bytes = Data(inboundBuffer.prefix(count))
        inboundBuffer.removeFirst(count)
        return .init(status: count == maximumByteCount ? DC_STATUS_SUCCESS : DC_STATUS_TIMEOUT, bytes: bytes)
    }

    func handleWrite(_ data: Data) -> BLEStreamWriteResult {
        condition.lock()
        let timeout = readTimeoutMilliseconds
        let unavailable = closed || terminalStatus != nil
        condition.unlock()
        if unavailable { return .init(status: .noDevice, bytesWritten: 0) }
        return session.write(data, timeoutMilliseconds: timeout)
    }

    func finishPendingWrites(timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        condition.lock()
        let unavailable = closed || terminalStatus != nil
        condition.unlock()
        guard !unavailable else { return .noDevice }
        return session.finishPendingWrites(timeoutMilliseconds: timeoutMilliseconds)
    }

    /// Wake pending C reads on disconnect or cancellation instead of timing out.
    func finish(status: BLEStreamOperationStatus = .noDevice) {
        condition.lock()
        if terminalStatus == nil { terminalStatus = status.dcStatus }
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        finish(status: .cancelled)
        _ = handleClose()
    }

    func handleIOCTL(request: UInt32, data: UnsafeMutableRawPointer?, size: Int) -> dc_status_t {
        switch request {
        case DC_IOCTL_BLE_GET_NAME:
            return handleGetName(data: data, size: size)
        case DC_IOCTL_BLE_GET_PINCODE, DC_IOCTL_BLE_GET_ACCESSCODE, DC_IOCTL_BLE_SET_ACCESSCODE:
            return DC_STATUS_UNSUPPORTED
        case DC_IOCTL_BLE_CHARACTERISTIC_READ:
            return handleCharacteristicRead(data: data, size: size)
        case DC_IOCTL_BLE_CHARACTERISTIC_WRITE:
            return handleCharacteristicWrite(data: data, size: size)
        default:
            return DC_STATUS_UNSUPPORTED
        }
    }

    func handlePurge(direction: dc_direction_t) -> dc_status_t {
        condition.lock()
        if direction == DC_DIRECTION_INPUT || direction == DC_DIRECTION_ALL {
            inboundBuffer.removeAll(keepingCapacity: true)
            inboundPackets.removeAll(keepingCapacity: true)
        }
        condition.unlock()
        return DC_STATUS_SUCCESS
    }

    func handleClose() -> dc_status_t {
        condition.lock()
        guard !closed else { condition.unlock(); return DC_STATUS_SUCCESS }
        closed = true
        inboundPackets.removeAll()
        inboundBuffer.removeAll(keepingCapacity: false)
        condition.broadcast()
        condition.unlock()
        session.close()
        return DC_STATUS_SUCCESS
    }

    private func waitForBytesLocked(minimumCount: Int, timeoutMilliseconds: Int) -> Bool {
        func ready() -> Bool {
            readMode == .notificationPackets ? !inboundPackets.isEmpty : inboundBuffer.count >= minimumCount
        }
        if minimumCount == 0 || ready() {
            return true
        }

        if timeoutMilliseconds == 0 || closed || terminalStatus != nil {
            return false
        }

        if timeoutMilliseconds < 0 {
            while !ready() && !closed && terminalStatus == nil {
                condition.wait()
            }
            return ready()
        }

        let deadline = Date(timeIntervalSinceNow: TimeInterval(timeoutMilliseconds) / 1_000)
        while !ready() && !closed && terminalStatus == nil {
            if !condition.wait(until: deadline) {
                break
            }
        }
        return ready()
    }

    private func handleGetName(data: UnsafeMutableRawPointer?, size: Int) -> dc_status_t {
        guard let data, size > 0 else {
            return DC_STATUS_INVALIDARGS
        }
        guard let deviceName = session.deviceName else {
            return DC_STATUS_UNSUPPORTED
        }

        var bytes = Array(deviceName.utf8.prefix(max(size - 1, 0)))
        bytes.append(0)
        data.copyMemory(from: bytes, byteCount: bytes.count)
        return DC_STATUS_SUCCESS
    }

    private func handleCharacteristicRead(data: UnsafeMutableRawPointer?, size: Int) -> dc_status_t {
        guard let data, size >= 16 else {
            return DC_STATUS_INVALIDARGS
        }

        let uuid = data.loadUUID()
        let maximumLength = size - 16
        let result = session.readCharacteristic(
            uuid: uuid,
            maximumLength: maximumLength,
            timeoutMilliseconds: readTimeoutMilliseconds
        )
        guard result.status == .success else {
            return result.status.dcStatus
        }
        guard result.data.count <= maximumLength else {
            return DC_STATUS_INVALIDARGS
        }

        data.advanced(by: 16).copyMemory(from: [UInt8](result.data), byteCount: result.data.count)
        return DC_STATUS_SUCCESS
    }

    private func handleCharacteristicWrite(data: UnsafeMutableRawPointer?, size: Int) -> dc_status_t {
        guard let data, size >= 16 else {
            return DC_STATUS_INVALIDARGS
        }

        let uuid = data.loadUUID()
        let payload = Data(bytes: data.advanced(by: 16), count: size - 16)
        return session.writeCharacteristic(
            uuid: uuid,
            data: payload,
            timeoutMilliseconds: readTimeoutMilliseconds
        ).dcStatus
    }
}

private extension BLECustomStream {
    static let callbacks = dc_custom_cbs_t(
        set_timeout: { userdata, timeout in
            stream(from: userdata)?.handleSetTimeout(milliseconds: timeout) ?? DC_STATUS_INVALIDARGS
        },
        set_break: { _, _ in DC_STATUS_UNSUPPORTED },
        set_dtr: { _, _ in DC_STATUS_UNSUPPORTED },
        set_rts: { _, _ in DC_STATUS_UNSUPPORTED },
        get_lines: { _, value in
            value?.pointee = 0
            return DC_STATUS_SUCCESS
        },
        get_available: { userdata, value in
            value?.pointee = stream(from: userdata)?.availableByteCount ?? 0
            return DC_STATUS_SUCCESS
        },
        configure: { _, _, _, _, _, _ in DC_STATUS_SUCCESS },
        poll: { userdata, timeout in
            stream(from: userdata)?.handlePoll(timeoutMilliseconds: timeout) ?? DC_STATUS_INVALIDARGS
        },
        read: { userdata, data, size, actual in
            guard let stream = stream(from: userdata), let data else {
                actual?.pointee = 0
                return DC_STATUS_INVALIDARGS
            }

            let result = stream.handleRead(maximumByteCount: size)
            actual?.pointee = result.bytes.count
            data.copyMemory(from: [UInt8](result.bytes), byteCount: result.bytes.count)
            return result.status
        },
        write: { userdata, data, size, actual in
            guard let stream = stream(from: userdata), let data else {
                actual?.pointee = 0
                return DC_STATUS_INVALIDARGS
            }

            let bytes = Data(bytes: data, count: size)
            let result = stream.handleWrite(bytes)
            actual?.pointee = result.bytesWritten
            return result.status.dcStatus
        },
        ioctl: { userdata, request, data, size in
            stream(from: userdata)?.handleIOCTL(request: request, data: data, size: size) ?? DC_STATUS_INVALIDARGS
        },
        flush: { _ in DC_STATUS_SUCCESS },
        purge: { userdata, direction in
            stream(from: userdata)?.handlePurge(direction: direction) ?? DC_STATUS_INVALIDARGS
        },
        sleep: { _, milliseconds in
            Thread.sleep(forTimeInterval: TimeInterval(milliseconds) / 1_000)
            return DC_STATUS_SUCCESS
        },
        close: { userdata in
            guard let userdata else {
                return DC_STATUS_INVALIDARGS
            }

            let unmanaged = Unmanaged<BLECustomStream>.fromOpaque(userdata)
            let stream = unmanaged.takeUnretainedValue()
            let status = stream.handleClose()
            unmanaged.release()
            return status
        }
    )

    static func stream(from userdata: UnsafeMutableRawPointer?) -> BLECustomStream? {
        guard let userdata else {
            return nil
        }
        return Unmanaged<BLECustomStream>.fromOpaque(userdata).takeUnretainedValue()
    }
}

private extension UnsafeMutableRawPointer {
    func loadUUID() -> UUID {
        let bytes = bindMemory(to: UInt8.self, capacity: 16)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
