import Foundation

public enum DummyBluetoothAvailability: Sendable {
    case poweredOn, poweredOff, unauthorized, unsupported
}

/// Host-owned simulators use these values to drive their normal discovery/link UI.
/// No CBPeripheral or CBCentralManager is required.
public struct DummyDiveComputerConfiguration: Sendable {
    public var id: UUID
    public var name: String
    public var signalStrengths: [Int]
    public var availability: DummyBluetoothAvailability
    public var connectionDelayMilliseconds: UInt64
    public var setupError: DiveComputerError?
    public var downloadDelayMilliseconds: UInt64
    public var failureAfterDives: Int?
    public var fixtures: [DummyDiveFixture]?
    public var descriptor: DiveComputerDescriptor?
    /// False simulates a device that rejects clock writes.
    public var supportsTimeSync: Bool

    public init(
        id: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: String = "Teric",
        signalStrengths: [Int] = [-85, -55], availability: DummyBluetoothAvailability = .poweredOn,
        connectionDelayMilliseconds: UInt64 = 100, setupError: DiveComputerError? = nil,
        downloadDelayMilliseconds: UInt64 = 100, failureAfterDives: Int? = nil,
        fixtures: [DummyDiveFixture]? = nil, descriptor: DiveComputerDescriptor? = nil,
        supportsTimeSync: Bool = true
    ) {
        self.id = id
        self.name = name
        self.signalStrengths = signalStrengths
        self.availability = availability
        self.connectionDelayMilliseconds = connectionDelayMilliseconds
        self.setupError = setupError
        self.downloadDelayMilliseconds = downloadDelayMilliseconds
        self.failureAfterDives = failureAfterDives
        self.fixtures = fixtures
        self.descriptor = descriptor
        self.supportsTimeSync = supportsTimeSync
    }

    public func advertisement(at index: Int = 0) -> DiveComputerAdvertisement {
        .init(
            id: id, localName: name,
            rssi: signalStrengths.isEmpty ? -60 : signalStrengths[index % signalStrengths.count],
            serviceUUIDs: [ShearwaterBLE.serviceUUID.uuidString])
    }
    public func discovery(at index: Int = 0) throws -> DiveComputerDiscovery {
        try DiveComputerDiscoveryRules.discovery(advertisement: advertisement(at: index), isDummy: true)
    }
}

@MainActor
public final class DummyDiveComputerSession: DiveComputerSessionProviding {
    private let lifecycle = DiveSessionLifecycle()
    public var state: DiveComputerSessionState { lifecycle.state }
    public var events: AsyncStream<DiveComputerSessionState> { lifecycle.events }
    public init() {}

    public func attach(configuration: DummyDiveComputerConfiguration = .init()) async throws {
        try await lifecycle.attach(abort: {}) {
            try await Task.sleep(
                nanoseconds: min(configuration.connectionDelayMilliseconds, 60_000) * 1_000_000)
            if let error = configuration.setupError { throw error }
            return try DummyDiveComputer(
                descriptor: configuration.descriptor, fixtures: configuration.fixtures,
                delayMilliseconds: configuration.downloadDelayMilliseconds,
                failureAfterDives: configuration.failureAfterDives,
                supportsTimeSync: configuration.supportsTimeSync)
        }
    }
    public func download(
        options: DiveDownloadOptions = .init(), progress: (@Sendable (DiveDownloadProgress) -> Void)? = nil
    ) async throws -> DiveDownload {
        try await lifecycle.download(options: options, progress: progress)
    }
    public func syncTime(to date: Date, timeZone: TimeZone) async throws {
        try await lifecycle.syncTime(to: date, timeZone: timeZone)
    }
    public func detach() { lifecycle.detach() }
    public func linkDidDisconnect() { lifecycle.disconnected() }
    public func close() async { await lifecycle.close() }
}
