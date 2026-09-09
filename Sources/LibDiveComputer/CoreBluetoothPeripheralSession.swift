#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

struct CoreBluetoothStreamCharacteristics {
    var inboundCharacteristic: CBCharacteristic
    var writeCharacteristic: CBCharacteristic

    init(inboundCharacteristic: CBCharacteristic, writeCharacteristic: CBCharacteristic) {
        self.inboundCharacteristic = inboundCharacteristic
        self.writeCharacteristic = writeCharacteristic
    }
}

extension BLECustomStream {
    /// The peripheral's central must deliver callbacks on callbackQueue. Use
    /// notificationPackets for Shearwater; other callers retain byte-stream mode.
    convenience init(peripheral: CBPeripheral, characteristics: CoreBluetoothStreamCharacteristics,
                     callbackQueue: DispatchQueue = .main, readMode: BLEStreamReadMode = .byteStream) {
        let sink = DeferredBLEDataSink()
        let session = CoreBluetoothPeripheralSession(peripheral: peripheral, characteristics: characteristics,
            callbackQueue: callbackQueue, receivedDataHandler: { sink.stream?.receive($0) },
            failureHandler: { sink.stream?.finish(status: $0) })
        self.init(session: session, readMode: readMode)
        sink.stream = self
    }
}

/// Synchronous bridge for C worker threads. All CoreBluetooth access is dispatched
/// to the central's callback queue; never invoke blocking methods on that queue.
final class CoreBluetoothPeripheralSession: NSObject, BLEStreamSession, CBPeripheralDelegate, @unchecked Sendable {
    let deviceName: String?
    private let peripheral: CBPeripheral
    private let characteristics: CoreBluetoothStreamCharacteristics
    private let callbackQueue: DispatchQueue
    private let callbackQueueKey = DispatchSpecificKey<UInt8>()
    private let receivedDataHandler: (Data) -> Void
    private let failureHandler: (BLEStreamOperationStatus) -> Void
    private weak var previousDelegate: CBPeripheralDelegate?
    private let condition = NSCondition()
    private let shutdownWait = BLEShutdownWait()
    private var readyStatus: BLEStreamOperationStatus?
    private var pendingWriteStatus: BLEStreamOperationStatus?
    private var pendingReadUUID: CBUUID?
    private var pendingReadResult: BLEStreamCharacteristicReadResult?
    private var pendingWriteUUID: CBUUID?
    private var waitingWrite: (Data, CBCharacteristic)?
    private var closed = false

    init(peripheral: CBPeripheral, characteristics: CoreBluetoothStreamCharacteristics,
                callbackQueue: DispatchQueue = .main,
                receivedDataHandler: @escaping (Data) -> Void,
                failureHandler: @escaping (BLEStreamOperationStatus) -> Void = { _ in }) {
        self.peripheral = peripheral
        self.characteristics = characteristics
        self.callbackQueue = callbackQueue
        self.receivedDataHandler = receivedDataHandler
        self.failureHandler = failureHandler
        callbackQueue.setSpecific(key: callbackQueueKey, value: 1)
        self.deviceName = DispatchQueue.getSpecific(key: callbackQueueKey) != nil
            ? peripheral.name : callbackQueue.sync { peripheral.name }
        super.init()
        callbackQueue.async { [self] in
            condition.lock()
            defer { condition.unlock() }
            guard !closed else { return }
            previousDelegate = peripheral.delegate
            peripheral.delegate = self
            let inbound = characteristics.inboundCharacteristic
            guard inbound.properties.contains(.notify) || inbound.properties.contains(.indicate) else {
                readyStatus = .unsupported
                condition.broadcast()
                return
            }
            if inbound.isNotifying { readyStatus = .success; condition.broadcast() }
            else { peripheral.setNotifyValue(true, for: inbound) }
        }
    }

    func waitUntilReady(timeoutMilliseconds: Int = 10_000) async throws {
        try await withTaskCancellationHandler(operation: {
            let status: BLEStreamOperationStatus = await withCheckedContinuation { continuation in
                DispatchQueue.global().async { [self] in
                    condition.lock()
                    _ = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { readyStatus != nil || closed }
                    let status = closed ? BLEStreamOperationStatus.noDevice : (readyStatus ?? .timeout)
                    condition.unlock()
                    continuation.resume(returning: status)
                }
            }
            try Task.checkCancellation()
            try checkDC(status.dcStatus, "Enable BLE notifications")
        }, onCancel: { self.close() })
    }

    func write(_ data: Data, timeoutMilliseconds: Int) -> BLEStreamWriteResult {
        let status = write(data, characteristic: characteristics.writeCharacteristic, timeoutMilliseconds: timeoutMilliseconds)
        return .init(status: status, bytesWritten: status == .success ? data.count : 0)
    }

    private func write(_ data: Data, characteristic: CBCharacteristic, timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        guard !Thread.isMainThread, DispatchQueue.getSpecific(key: callbackQueueKey) == nil else { return .invalidArguments }
        condition.lock()
        guard !closed else { condition.unlock(); return .noDevice }
        pendingWriteStatus = nil
        pendingWriteUUID = nil
        _ = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { readyStatus != nil || closed }
        let ready = closed ? BLEStreamOperationStatus.noDevice : (readyStatus ?? .timeout)
        guard ready == .success else { condition.unlock(); return ready }
        callbackQueue.async { [self] in
            condition.lock()
            defer { condition.unlock() }
            guard !closed else { return }
            pendingWriteUUID = characteristic.uuid
            guard characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) else {
                pendingWriteStatus = .unsupported; condition.broadcast(); return
            }
            let type: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
            // C has already framed each Shearwater BLE packet. Splitting it here
            // would lose the two-byte frame header; fail explicitly if the MTU is too small.
            guard data.count <= peripheral.maximumWriteValueLength(for: type) else {
                pendingWriteStatus = .invalidArguments; condition.broadcast(); return
            }
            if type == .withoutResponse && !peripheral.canSendWriteWithoutResponse {
                waitingWrite = (data, characteristic)
            } else {
                peripheral.writeValue(data, for: characteristic, type: type)
                shutdownWait.recordWrite()
                if type == .withoutResponse { pendingWriteStatus = .success; condition.broadcast() }
            }
        }
        _ = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { pendingWriteStatus != nil || closed }
        let status = closed ? BLEStreamOperationStatus.noDevice : (pendingWriteStatus ?? .timeout)
        pendingWriteUUID = nil
        waitingWrite = nil
        condition.unlock()
        if status == .timeout { disconnect(status: .timeout) }
        return status
    }

    func readCharacteristic(uuid: UUID, maximumLength: Int, timeoutMilliseconds: Int) -> BLEStreamCharacteristicReadResult {
        guard !Thread.isMainThread, DispatchQueue.getSpecific(key: callbackQueueKey) == nil, maximumLength >= 0 else { return .init(status: .invalidArguments, data: Data()) }
        condition.lock()
        guard !closed else { condition.unlock(); return .init(status: .noDevice, data: Data()) }
        pendingReadUUID = CBUUID(nsuuid: uuid)
        pendingReadResult = nil
        callbackQueue.async { [self] in
            condition.lock()
            defer { condition.unlock() }
            guard !closed else { return }
            guard let characteristic = characteristic(for: uuid), characteristic.properties.contains(.read) else {
                pendingReadResult = .init(status: .unsupported, data: Data()); condition.broadcast(); return
            }
            peripheral.readValue(for: characteristic)
        }
        _ = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { pendingReadResult != nil || closed }
        let result = closed ? BLEStreamCharacteristicReadResult(status: .noDevice, data: Data())
            : (pendingReadResult ?? .init(status: .timeout, data: Data()))
        pendingReadUUID = nil
        condition.unlock()
        if result.status == .timeout { disconnect(status: .timeout) }
        if result.data.count > maximumLength { return .init(status: .invalidArguments, data: Data()) }
        return result
    }

    func writeCharacteristic(uuid: UUID, data: Data, timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        guard !Thread.isMainThread, DispatchQueue.getSpecific(key: callbackQueueKey) == nil else { return .invalidArguments }
        // Synchronous lookup is safe only from a C worker, never the callback queue.
        let found = callbackQueue.sync { characteristic(for: uuid) }
        guard let found else { return .unsupported }
        return write(data, characteristic: found, timeoutMilliseconds: timeoutMilliseconds)
    }

    func finishPendingWrites(timeoutMilliseconds: Int) -> BLEStreamOperationStatus {
        guard !Thread.isMainThread, DispatchQueue.getSpecific(key: callbackQueueKey) == nil else {
            return .invalidArguments
        }
        return shutdownWait.wait(milliseconds: timeoutMilliseconds)
    }

    func close() {
        shutdownWait.cancel()
        condition.lock()
        let wasClosed = closed
        closed = true
        waitingWrite = nil
        condition.broadcast()
        condition.unlock()
        guard !wasClosed else { return }
        callbackQueue.async { [self] in
            if peripheral.state == .connected && characteristics.inboundCharacteristic.isNotifying {
                peripheral.setNotifyValue(false, for: characteristics.inboundCharacteristic)
            }
            if peripheral.delegate === self { peripheral.delegate = previousDelegate }
        }
    }

    func disconnect(status: BLEStreamOperationStatus = .noDevice) {
        failureHandler(status)
        close()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic === characteristics.inboundCharacteristic else { return }
        condition.lock()
        readyStatus = error == nil && characteristic.isNotifying ? .success : .io
        condition.broadcast()
        condition.unlock()
        if error != nil || !characteristic.isNotifying { disconnect(status: .io) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic === characteristics.inboundCharacteristic {
            if error != nil { disconnect(status: .io); return }
            if let data = characteristic.value { receivedDataHandler(data) }
        }
        condition.lock()
        if pendingReadUUID == characteristic.uuid {
            pendingReadResult = .init(status: error == nil ? .success : .io, data: characteristic.value ?? Data())
            condition.broadcast()
        }
        condition.unlock()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        condition.lock()
        if pendingWriteUUID == characteristic.uuid {
            if error == nil { shutdownWait.recordWrite() }
            pendingWriteStatus = error == nil ? .success : .io
            condition.broadcast()
        }
        condition.unlock()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, let (data, characteristic) = waitingWrite, peripheral.canSendWriteWithoutResponse else { return }
        waitingWrite = nil
        peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
        shutdownWait.recordWrite()
        pendingWriteStatus = .success
        condition.broadcast()
    }

    private func characteristic(for uuid: UUID) -> CBCharacteristic? {
        let cbUUID = CBUUID(nsuuid: uuid)
        return peripheral.services?.flatMap { $0.characteristics ?? [] }.first { $0.uuid == cbUUID }
    }

    private func waitLocked(timeoutMilliseconds: Int, until predicate: () -> Bool) -> Bool {
        if predicate() { return true }
        if timeoutMilliseconds == 0 { return false }
        if timeoutMilliseconds < 0 {
            while !predicate() { condition.wait() }
            return true
        }
        let deadline = Date(timeIntervalSinceNow: TimeInterval(timeoutMilliseconds) / 1_000)
        while !predicate() { if !condition.wait(until: deadline) { break } }
        return predicate()
    }
}

private final class DeferredBLEDataSink {
    weak var stream: BLECustomStream?
}
#endif
