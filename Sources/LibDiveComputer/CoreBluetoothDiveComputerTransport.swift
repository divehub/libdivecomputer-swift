#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import Clibdivecomputer

public enum ShearwaterBLE {
    // Same service used by the reference Swift project. Characteristic roles are
    // discovered from their properties within this service, never other services.
    public static let serviceUUID = UUID(uuidString: "FE25C237-0ECE-443C-B0AA-E02033E7029D")!
}

/// One central and one active connection. Keep this transport for the lifetime of
/// the scan and device session. Product selection is explicit: an advertisement
/// identifies the service, but does not reliably identify the exact C parser model.
@MainActor
public final class CoreBluetoothDiveComputerTransport: NSObject, DiveComputerTransport, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var discovered: [UUID: (CBPeripheral, DiveComputerDiscovery)] = [:]
    private var scanContinuation: CheckedContinuation<[DiveComputerDiscovery], Error>?
    private var connectContinuation: CheckedContinuation<CoreBluetoothStreamCharacteristics, Error>?
    private var timer: Task<Void, Never>?
    private var operationID: UUID?
    private var activePeripheral: CBPeripheral?
    private var connectionID: UUID?
    private var session: CoreBluetoothPeripheralSession?
    private let connectionTimeout: TimeInterval

    public init(connectionTimeout: TimeInterval = 15) {
        self.connectionTimeout = connectionTimeout
        super.init()
    }

    public func scan(timeout: TimeInterval = 10) async throws -> [DiveComputerDiscovery] {
        try validate(timeout)
        guard operationID == nil, activePeripheral == nil else { throw DiveComputerError("Bluetooth transport is busy") }
        try Task.checkCancellation()
        let id = UUID()
        operationID = id
        discovered.removeAll()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                scanContinuation = continuation
                scheduleTimeout(timeout, id: id) { [weak self] in
                    guard let self else { return }
                    if self.central.state == .poweredOn { self.finishScan() }
                    else { self.fail(DiveComputerError("Bluetooth did not become ready before the scan timeout")) }
                }
                if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
                startScanIfReady()
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                guard self?.operationID == id else { return }
                self?.fail(CancellationError())
            }
        })
    }

    public func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor) async throws -> any DiveComputerDevice {
        try validate(connectionTimeout)
        try Task.checkCancellation()
        guard descriptor.vendor == "Shearwater", descriptor.family == DC_FAMILY_SHEARWATER_PETREL.rawValue,
              descriptor.supportsBLE else { throw DiveComputerError("BLE connection currently supports Shearwater Petrel-family models with BLE") }
        guard operationID == nil, activePeripheral == nil else { throw DiveComputerError("Bluetooth transport is busy") }
        guard !discovery.isDummy, let (peripheral, _) = discovered[discovery.id], central?.state == .poweredOn else {
            throw DiveComputerError("Device is unavailable; scan again")
        }
        guard peripheral.state == .disconnected else { throw DiveComputerError("Previous Bluetooth connection is still closing; scan again shortly") }
        let id = UUID()
        operationID = id
        connectionID = id
        activePeripheral = peripheral
        do {
            let characteristics: CoreBluetoothStreamCharacteristics = try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    connectContinuation = continuation
                    scheduleTimeout(connectionTimeout, id: id) { [weak self] in
                        self?.fail(DiveComputerError("Bluetooth connection or service discovery timed out"))
                    }
                    central.connect(peripheral)
                }
            }, onCancel: {
                Task { @MainActor [weak self] in
                    guard self?.connectionID == id else { return }
                    self?.fail(CancellationError())
                }
            })
            try Task.checkCancellation()
            let sink = BluetoothStreamSink()
            let session = CoreBluetoothPeripheralSession(peripheral: peripheral, characteristics: characteristics,
                receivedDataHandler: { sink.stream?.receive($0) }, failureHandler: { sink.stream?.finish(status: $0) })
            self.session = session
            let stream = BLECustomStream(session: session, readMode: .notificationPackets)
            sink.stream = stream
            try await session.waitUntilReady(timeoutMilliseconds: Int(connectionTimeout * 1_000))
            let device = try await CBackedDiveComputer.open(descriptor: descriptor, stream: stream, onClose: { [self] in
                Task { @MainActor in self.releaseConnection(id: id) }
            })
            try Task.checkCancellation()
            guard connectionID == id, peripheral.state == .connected else {
                await device.close()
                throw DiveComputerError("Device disconnected while opening")
            }
            return device
        } catch {
            releaseConnection(id: id)
            try Task.checkCancellation()
            throw error
        }
    }

    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { handleState(central) }
    }

    private func handleState(_ central: CBCentralManager) {
        if central.state == .poweredOn { startScanIfReady(); return }
        switch central.state {
        case .unauthorized: fail(DiveComputerError("Bluetooth access denied. Allow your app or terminal in System Settings > Privacy & Security > Bluetooth."))
        case .unsupported: fail(DiveComputerError("Bluetooth Low Energy is unavailable on this machine"))
        case .poweredOff: fail(DiveComputerError("Bluetooth is powered off"))
        case .resetting:
            if activePeripheral != nil { fail(DiveComputerError("Bluetooth is resetting")) }
        default: break
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated { handleDiscovery(central, peripheral: peripheral, advertisementData: advertisementData, rssi: RSSI) }
    }

    private func handleDiscovery(_ central: CBCentralManager, peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanContinuation != nil else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Shearwater"
        discovered[peripheral.identifier] = (peripheral, .init(id: peripheral.identifier, name: name, rssi: RSSI.intValue))
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated { handleConnection(central, peripheral: peripheral) }
    }

    private func handleConnection(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard peripheral === activePeripheral, connectContinuation != nil else {
            central.cancelPeripheralConnection(peripheral); return
        }
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(nsuuid: ShearwaterBLE.serviceUUID)])
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleConnectionFailure(central, peripheral: peripheral, error: error) }
    }

    private func handleConnectionFailure(_ central: CBCentralManager, peripheral: CBPeripheral, error: Error?) {
        guard peripheral === activePeripheral else { return }
        fail(error ?? DiveComputerError("Bluetooth connection failed"))
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleDisconnection(central, peripheral: peripheral, error: error) }
    }

    private func handleDisconnection(_ central: CBCentralManager, peripheral: CBPeripheral, error: Error?) {
        guard peripheral === activePeripheral else { return }
        session?.disconnect()
        fail(error ?? DiveComputerError("Bluetooth device disconnected"))
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated { handleServices(peripheral, error: error) }
    }

    private func handleServices(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral === activePeripheral, connectContinuation != nil else { return }
        if let error { fail(error); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(nsuuid: ShearwaterBLE.serviceUUID) }) else {
            fail(DiveComputerError("Shearwater BLE service is missing")); return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated { handleCharacteristics(peripheral, service: service, error: error) }
    }

    private func handleCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard peripheral === activePeripheral, connectContinuation != nil else { return }
        if let error { fail(error); return }
        let characteristics = service.characteristics ?? []
        let writes = characteristics.filter { $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse) }
        let notifications = characteristics.filter { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
        guard writes.count == 1, notifications.count == 1 else {
            let detail = characteristics.map { "\($0.uuid.uuidString):0x\(String($0.properties.rawValue, radix: 16))" }.joined(separator: ", ")
            fail(DiveComputerError("Expected one writable and one notifying characteristic in Shearwater service; found [\(detail)]")); return
        }
        timer?.cancel(); timer = nil
        operationID = nil
        let continuation = connectContinuation
        connectContinuation = nil
        continuation?.resume(returning: .init(inboundCharacteristic: notifications[0], writeCharacteristic: writes[0]))
    }

    private func startScanIfReady() {
        guard scanContinuation != nil, let central else { return }
        switch central.state {
        case .poweredOn:
            if !central.isScanning { central.scanForPeripherals(withServices: [CBUUID(nsuuid: ShearwaterBLE.serviceUUID)]) }
        case .poweredOff, .unauthorized, .unsupported: centralManagerDidUpdateState(central)
        default: break
        }
    }

    private func finishScan() {
        central?.stopScan()
        timer?.cancel(); timer = nil
        operationID = nil
        let continuation = scanContinuation
        scanContinuation = nil
        continuation?.resume(returning: discovered.values.map(\.1).sorted { $0.id.uuidString < $1.id.uuidString })
    }

    private func fail(_ error: Error) {
        central?.stopScan()
        timer?.cancel(); timer = nil
        operationID = nil
        let scan = scanContinuation, connect = connectContinuation
        scanContinuation = nil; connectContinuation = nil
        if let id = connectionID { releaseConnection(id: id) }
        scan?.resume(throwing: error)
        connect?.resume(throwing: error)
    }

    private func releaseConnection(id: UUID) {
        guard connectionID == id else { return }
        session?.disconnect()
        session = nil
        if let peripheral = activePeripheral, peripheral.state != .disconnected { central.cancelPeripheralConnection(peripheral) }
        activePeripheral = nil
        connectionID = nil
    }

    private func scheduleTimeout(_ seconds: TimeInterval, id: UUID, action: @escaping @MainActor () -> Void) {
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard self?.operationID == id else { return }
            action()
        }
    }

    private func validate(_ timeout: TimeInterval) throws {
        guard timeout.isFinite, timeout > 0, timeout <= 3_600 else { throw DiveComputerError("Bluetooth timeout must be between 0 and 3600 seconds") }
    }
}

private final class BluetoothStreamSink {
    weak var stream: BLECustomStream?
}
#endif
