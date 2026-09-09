#if canImport(CoreBluetooth)
    import CoreBluetooth
    import Foundation
    import LibDiveComputer

    /// The executable is the Bluetooth host; the library owns only the attached session.
    @MainActor
    final class CLIBluetoothTransport: NSObject, CLITransport, CBCentralManagerDelegate {
        private var central: CBCentralManager?
        private var discoveries: [UUID: (CBPeripheral, DiveComputerDiscovery)] = [:]
        private var scanContinuation: CheckedContinuation<[DiveComputerDiscovery], Error>?
        private var connectContinuation: CheckedContinuation<Void, Error>?
        private var timer: Task<Void, Never>?
        private var operationID: UUID?
        private var activePeripheral: CBPeripheral?
        private let session = DiveComputerSession()

        func scan(timeout: TimeInterval) async throws -> [DiveComputerDiscovery] {
            guard operationID == nil, activePeripheral == nil else {
                throw DiveComputerError(.busy, "Bluetooth host is busy")
            }
            try Task.checkCancellation()
            discoveries.removeAll()
            let id = UUID()
            operationID = id
            return try await withTaskCancellationHandler(
                operation: {
                    try await withCheckedThrowingContinuation { continuation in
                        scanContinuation = continuation
                        timer = Task { [weak self] in
                            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch {
                                return
                            }
                            guard let self, operationID == id else { return }
                            if central?.state == .poweredOn {
                                finishScan()
                            } else {
                                fail(
                                    DiveComputerError(
                                        "Bluetooth did not become ready before the scan timeout"))
                            }
                        }
                        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
                        startScanIfReady()
                    }
                },
                onCancel: {
                    Task { @MainActor [weak self] in
                        guard self?.operationID == id else { return }
                        self?.fail(CancellationError())
                    }
                })
        }

        func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor?) async throws
            -> any DiveComputerSessionProviding
        {
            _ = try discovery.identification.resolve(descriptorOverride: descriptor)
            try Task.checkCancellation()
            guard operationID == nil, activePeripheral == nil else {
                throw DiveComputerError(.busy, "Bluetooth host is busy")
            }
            guard let (peripheral, _) = discoveries[discovery.id], central?.state == .poweredOn,
                peripheral.state == .disconnected
            else { throw DiveComputerError("Device is unavailable; scan again") }
            let id = UUID()
            operationID = id
            activePeripheral = peripheral
            do {
                try await withTaskCancellationHandler(
                    operation: {
                        try await withCheckedThrowingContinuation { continuation in
                            connectContinuation = continuation
                            timer = Task { [weak self] in
                                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                                guard self?.operationID == id else { return }
                                self?.fail(DiveComputerError("Bluetooth connection timed out"))
                            }
                            central?.connect(peripheral)
                        }
                        try await session.attach(
                            to: peripheral, identification: discovery.identification,
                            descriptorOverride: descriptor)
                    },
                    onCancel: {
                        Task { @MainActor [weak self] in
                            guard self?.operationID == id else { return }
                            self?.fail(CancellationError())
                        }
                    })
                try Task.checkCancellation()
                guard activePeripheral === peripheral, peripheral.state == .connected else {
                    throw DiveComputerError(.disconnected, "Device disconnected while attaching")
                }
                operationID = nil
                return session
            } catch {
                disconnect()
                throw error
            }
        }

        func disconnect() {
            central?.stopScan()
            timer?.cancel()
            timer = nil
            session.detach()
            if let activePeripheral, activePeripheral.state != .disconnected {
                central?.cancelPeripheralConnection(activePeripheral)
            }
            activePeripheral = nil
            operationID = nil
            let scan = scanContinuation
            scanContinuation = nil
            let connect = connectContinuation
            connectContinuation = nil
            scan?.resume(throwing: CancellationError())
            connect?.resume(throwing: CancellationError())
        }

        nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
            MainActor.assumeIsolated {
                switch central.state {
                case .poweredOn: startScanIfReady()
                case .unauthorized:
                    fail(
                        DiveComputerError(
                            "Bluetooth access denied; allow the CLI host in System Settings > Privacy & Security > Bluetooth"
                        ))
                case .unsupported: fail(DiveComputerError("Bluetooth Low Energy is unavailable"))
                case .poweredOff: fail(DiveComputerError("Bluetooth is powered off"))
                case .resetting:
                    if activePeripheral != nil { fail(DiveComputerError("Bluetooth is resetting")) }
                default: break
                }
            }
        }
        nonisolated func centralManager(
            _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any], rssi RSSI: NSNumber
        ) {
            MainActor.assumeIsolated {
                guard scanContinuation != nil else { return }
                let services =
                    (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
                    + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
                let serviceData =
                    advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
                let advertisement = DiveComputerAdvertisement(
                    id: peripheral.identifier,
                    localName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                    peripheralName: peripheral.name, rssi: RSSI.intValue,
                    serviceUUIDs: services.map(\.uuidString),
                    manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
                    serviceData: Dictionary(
                        uniqueKeysWithValues: serviceData.map { ($0.key.uuidString, $0.value) }))
                do {
                    let discovery = try DiveComputerDiscoveryRules.discovery(advertisement: advertisement)
                    guard discovery.identification.state != .unrecognized else { return }
                    discoveries[discovery.id] = (peripheral, discovery)
                } catch { fail(error) }
            }
        }
        nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            MainActor.assumeIsolated {
                guard activePeripheral === peripheral, let continuation = connectContinuation else {
                    central.cancelPeripheralConnection(peripheral)
                    return
                }
                timer?.cancel()
                timer = nil
                connectContinuation = nil
                continuation.resume()
            }
        }
        nonisolated func centralManager(
            _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
        ) {
            MainActor.assumeIsolated {
                guard activePeripheral === peripheral else { return }
                fail(error ?? DiveComputerError("Bluetooth connection failed"))
            }
        }
        nonisolated func centralManager(
            _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
        ) {
            MainActor.assumeIsolated {
                guard activePeripheral === peripheral else { return }
                session.linkDidDisconnect()
                fail(error ?? DiveComputerError(.disconnected, "Bluetooth device disconnected"))
            }
        }
        private func startScanIfReady() {
            guard scanContinuation != nil, let central, central.state == .poweredOn else { return }
            if !central.isScanning {
                central.scanForPeripherals(
                    withServices: DiveComputerDiscoveryRules.serviceUUIDs,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            }
        }
        private func finishScan() {
            central?.stopScan()
            timer?.cancel()
            timer = nil
            operationID = nil
            let continuation = scanContinuation
            scanContinuation = nil
            continuation?.resume(
                returning: discoveries.values.map(\.1).sorted { $0.id.uuidString < $1.id.uuidString })
        }
        private func fail(_ error: Error) {
            let scan = scanContinuation
            let connect = connectContinuation
            scanContinuation = nil
            connectContinuation = nil
            disconnect()
            scan?.resume(throwing: error)
            connect?.resume(throwing: error)
        }
    }
#endif
