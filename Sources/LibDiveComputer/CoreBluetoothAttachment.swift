#if canImport(CoreBluetooth)
    @preconcurrency import CoreBluetooth
    import Foundation

    /// Setup delegate is unique to one attachment. All GATT setup state is confined
    /// to the host callback queue; cancellation also wakes a subsequently installed stream.
    final class CoreBluetoothAttachment: NSObject, CBPeripheralDelegate, @unchecked Sendable {
        private let peripheral: CBPeripheral
        private let queue: DispatchQueue
        private var continuation: CheckedContinuation<CoreBluetoothStreamCharacteristics, Error>?
        private var timer: DispatchWorkItem?
        private let lock = NSLock()
        private var cancelled = false
        private var streamSession: CoreBluetoothPeripheralSession?

        init(peripheral: CBPeripheral, queue: DispatchQueue) {
            self.peripheral = peripheral
            self.queue = queue
        }

        func discover(timeout: TimeInterval) async throws -> CoreBluetoothStreamCharacteristics {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard peripheral.state == .connected else {
                        continuation.resume(
                            throwing: DiveComputerError(
                                .disconnected, "Host must connect the peripheral before attaching"))
                        return
                    }
                    guard peripheral.delegate == nil else {
                        continuation.resume(
                            throwing: DiveComputerError(
                                .busy, "The peripheral already has a protocol delegate"))
                        return
                    }
                    self.continuation = continuation
                    peripheral.delegate = self
                    let timer = DispatchWorkItem { [weak self] in
                        self?.finish(
                            .failure(DiveComputerError(.setupTimeout, "BLE service discovery timed out")))
                    }
                    self.timer = timer
                    queue.asyncAfter(deadline: .now() + timeout, execute: timer)
                    peripheral.discoverServices([CBUUID(nsuuid: ShearwaterBLE.serviceUUID)])
                }
            }
        }

        func install(_ session: CoreBluetoothPeripheralSession) {
            lock.lock()
            streamSession = session
            let shouldCancel = cancelled
            lock.unlock()
            if shouldCancel { session.disconnect() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let session = streamSession
            lock.unlock()
            session?.disconnect()
            queue.async { [self] in
                finish(.failure(CancellationError()))
                if peripheral.delegate === self { peripheral.delegate = nil }
            }
        }
        private var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
            guard continuation != nil, !isCancelled else { return }
            if let error {
                finish(.failure(error))
                return
            }
            guard
                let service = peripheral.services?.first(where: {
                    $0.uuid == CBUUID(nsuuid: ShearwaterBLE.serviceUUID)
                })
            else {
                finish(.failure(DiveComputerError(.unsupportedProfile, "Shearwater BLE service is missing")))
                return
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }

        func peripheral(
            _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
        ) {
            guard continuation != nil, !isCancelled, service.uuid == CBUUID(nsuuid: ShearwaterBLE.serviceUUID)
            else { return }
            if let error {
                finish(.failure(error))
                return
            }
            let characteristics = service.characteristics ?? []
            let writes = characteristics.filter {
                $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)
            }
            let notifications = characteristics.filter {
                $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            }
            guard writes.count == 1, notifications.count == 1 else {
                let detail = characteristics.map {
                    "\($0.uuid.uuidString):0x\(String($0.properties.rawValue, radix: 16))"
                }.joined(separator: ", ")
                finish(
                    .failure(
                        DiveComputerError(
                            .unsupportedProfile,
                            "Expected one writable and one notifying characteristic; found [\(detail)]")))
                return
            }
            finish(.success(.init(inboundCharacteristic: notifications[0], writeCharacteristic: writes[0])))
        }

        private func finish(_ result: Result<CoreBluetoothStreamCharacteristics, Error>) {
            timer?.cancel()
            timer = nil
            let pending = continuation
            continuation = nil
            if peripheral.delegate === self { peripheral.delegate = nil }
            pending?.resume(with: result)
        }
    }
#endif
