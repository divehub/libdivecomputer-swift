#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

public struct CoreBluetoothStreamCharacteristics {
    public var inboundCharacteristic: CBCharacteristic
    public var writeCharacteristic: CBCharacteristic

    public init(inboundCharacteristic: CBCharacteristic, writeCharacteristic: CBCharacteristic) {
        self.inboundCharacteristic = inboundCharacteristic
        self.writeCharacteristic = writeCharacteristic
    }
}

public extension BLECustomStream {
    convenience init(peripheral: CBPeripheral, characteristics: CoreBluetoothStreamCharacteristics) {
        let sink = DeferredBLEDataSink()
        let session = CoreBluetoothPeripheralSession(
            peripheral: peripheral,
            characteristics: characteristics,
            receivedDataHandler: { data in
                sink.receive(data)
            }
        )
        self.init(session: session)
        sink.stream = self
    }
}

public final class CoreBluetoothPeripheralSession: NSObject, BLEStreamSession, CBPeripheralDelegate {
    public private(set) var deviceName: String?

    private let peripheral: CBPeripheral
    private let characteristics: CoreBluetoothStreamCharacteristics
    private let receivedDataHandler: (Data) -> Void
    private weak var previousDelegate: CBPeripheralDelegate?
    private let condition = NSCondition()
    private var pendingWriteStatus: BLEStreamOperationStatus?
    private var pendingReadUUID: CBUUID?
    private var pendingReadResult: BLEStreamCharacteristicReadResult?
    private var closed = false

    public init(
        peripheral: CBPeripheral,
        characteristics: CoreBluetoothStreamCharacteristics,
        receivedDataHandler: @escaping (Data) -> Void
    ) {
        self.peripheral = peripheral
        self.characteristics = characteristics
        self.receivedDataHandler = receivedDataHandler
        self.deviceName = peripheral.name
        self.previousDelegate = peripheral.delegate
        super.init()

        peripheral.delegate = self
        if characteristics.inboundCharacteristic.properties.contains(.notify)
            || characteristics.inboundCharacteristic.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: characteristics.inboundCharacteristic)
        }
    }

    public func write(_ data: Data, timeoutMilliseconds: Int) -> BLEStreamWriteResult {
        guard !Thread.isMainThread else {
            return BLEStreamWriteResult(status: .invalidArguments, bytesWritten: 0)
        }
        guard !closed else {
            return BLEStreamWriteResult(status: .noDevice, bytesWritten: 0)
        }

        let writeType = preferredWriteType(for: characteristics.writeCharacteristic)
        if writeType == .withoutResponse {
            peripheral.writeValue(data, for: characteristics.writeCharacteristic, type: writeType)
            return BLEStreamWriteResult(status: .success, bytesWritten: data.count)
        }

        condition.lock()
        pendingWriteStatus = nil
        peripheral.writeValue(data, for: characteristics.writeCharacteristic, type: writeType)
        let completed = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { pendingWriteStatus != nil || closed }
        let status = completed ? (pendingWriteStatus ?? .noDevice) : .timeout
        pendingWriteStatus = nil
        condition.unlock()

        return BLEStreamWriteResult(status: status, bytesWritten: status == .success ? data.count : 0)
    }

    public func readCharacteristic(
        uuid: UUID,
        maximumLength: Int,
        timeoutMilliseconds: Int
    ) -> BLEStreamCharacteristicReadResult {
        guard !Thread.isMainThread else {
            return BLEStreamCharacteristicReadResult(status: .invalidArguments, data: Data())
        }
        guard !closed else {
            return BLEStreamCharacteristicReadResult(status: .noDevice, data: Data())
        }
        guard let characteristic = characteristic(for: uuid) else {
            return BLEStreamCharacteristicReadResult(status: .unsupported, data: Data())
        }

        condition.lock()
        pendingReadUUID = characteristic.uuid
        pendingReadResult = nil
        peripheral.readValue(for: characteristic)
        let completed = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { pendingReadResult != nil || closed }
        let result = completed
            ? (pendingReadResult ?? BLEStreamCharacteristicReadResult(status: .noDevice, data: Data()))
            : BLEStreamCharacteristicReadResult(status: .timeout, data: Data())
        pendingReadUUID = nil
        pendingReadResult = nil
        condition.unlock()

        if result.status == .success && result.data.count > maximumLength {
            return BLEStreamCharacteristicReadResult(status: .invalidArguments, data: Data())
        }
        return result
    }

    public func writeCharacteristic(
        uuid: UUID,
        data: Data,
        timeoutMilliseconds: Int
    ) -> BLEStreamOperationStatus {
        guard !Thread.isMainThread else {
            return .invalidArguments
        }
        guard !closed else {
            return .noDevice
        }
        guard let characteristic = characteristic(for: uuid) else {
            return .unsupported
        }

        let writeType = preferredWriteType(for: characteristic)
        if writeType == .withoutResponse {
            peripheral.writeValue(data, for: characteristic, type: writeType)
            return .success
        }

        condition.lock()
        pendingWriteStatus = nil
        peripheral.writeValue(data, for: characteristic, type: writeType)
        let completed = waitLocked(timeoutMilliseconds: timeoutMilliseconds) { pendingWriteStatus != nil || closed }
        let status = completed ? (pendingWriteStatus ?? .noDevice) : .timeout
        pendingWriteStatus = nil
        condition.unlock()
        return status
    }

    public func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()

        if characteristics.inboundCharacteristic.isNotifying {
            peripheral.setNotifyValue(false, for: characteristics.inboundCharacteristic)
        }
        if peripheral.delegate === self {
            peripheral.delegate = previousDelegate
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == characteristics.inboundCharacteristic.uuid,
           let data = characteristic.value,
           error == nil {
            receivedDataHandler(data)
        }

        condition.lock()
        if pendingReadUUID == characteristic.uuid {
            if error != nil {
                pendingReadResult = BLEStreamCharacteristicReadResult(status: .io, data: Data())
            } else {
                pendingReadResult = BLEStreamCharacteristicReadResult(status: .success, data: characteristic.value ?? Data())
            }
            condition.broadcast()
        }
        condition.unlock()
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        condition.lock()
        pendingWriteStatus = error == nil ? .success : .io
        condition.broadcast()
        condition.unlock()
    }

    private func preferredWriteType(for characteristic: CBCharacteristic) -> CBCharacteristicWriteType {
        if characteristic.properties.contains(.write) {
            return .withResponse
        }
        return .withoutResponse
    }

    private func characteristic(for uuid: UUID) -> CBCharacteristic? {
        let cbUUID = CBUUID(nsuuid: uuid)
        return peripheral.services?
            .lazy
            .compactMap(\.characteristics)
            .flatMap { $0 }
            .first { $0.uuid == cbUUID }
    }

    private func waitLocked(timeoutMilliseconds: Int, until predicate: () -> Bool) -> Bool {
        if predicate() {
            return true
        }
        if timeoutMilliseconds == 0 {
            return false
        }
        if timeoutMilliseconds < 0 {
            while !predicate() {
                condition.wait()
            }
            return true
        }

        let deadline = Date(timeIntervalSinceNow: TimeInterval(timeoutMilliseconds) / 1_000)
        while !predicate() {
            if !condition.wait(until: deadline) {
                break
            }
        }
        return predicate()
    }
}

private final class DeferredBLEDataSink {
    weak var stream: BLECustomStream?

    func receive(_ data: Data) {
        stream?.receive(data)
    }
}
#endif
