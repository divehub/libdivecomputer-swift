import Foundation

public struct DummyDiveFixture: Sendable {
    public let rawData: Data
    public let fingerprint: Data

    public init(rawData: Data, fingerprint: Data) {
        self.rawData = rawData
        self.fingerprint = fingerprint
    }

    public static func bundledTeric() throws -> Self {
        guard let url = Bundle.module.url(forResource: "teric", withExtension: "bin") else {
            throw DiveComputerError("Bundled Teric fixture is missing")
        }
        let rawData = try Data(contentsOf: url)
        // This fixture is a C-format Shearwater log; its callback fingerprint is at byte 12.
        return .init(rawData: rawData, fingerprint: rawData.subdata(in: 12..<16))
    }
}

/// App-level simulator, with real raw logs decoded by the C parser. It does not
/// emulate radio traffic. Fixtures must be ordered newest to oldest.
public actor DummyDiveComputer: DiveComputerDevice {
    public nonisolated let descriptor: DiveComputerDescriptor
    private let dives: [DiveLog]
    private let delayMilliseconds: UInt64
    private let failureAfterDives: Int?
    private var closed = false
    private var downloading = false

    public init(descriptor: DiveComputerDescriptor? = nil, fixtures: [DummyDiveFixture]? = nil,
                delayMilliseconds: UInt64 = 100, failureAfterDives: Int? = nil) throws {
        let selected = try descriptor ?? .shearwater(product: "Teric")
        if fixtures == nil && (selected.vendor != "Shearwater" || selected.product != "Teric") {
            throw DiveComputerError("Supply matching raw fixtures for a dummy model other than Teric")
        }
        self.descriptor = selected
        self.dives = try (fixtures ?? [.bundledTeric()]).map {
            try DiveLogParser.parse(data: $0.rawData, descriptor: selected, fingerprint: $0.fingerprint)
        }
        self.delayMilliseconds = delayMilliseconds
        self.failureAfterDives = failureAfterDives
    }

    public func download(options: DiveDownloadOptions = .init(),
                         progress: (@Sendable (DiveDownloadProgress) -> Void)? = nil) async throws -> DiveDownload {
        try options.validate()
        try checkOpen()
        guard !downloading else { throw DiveComputerError("A download is already running") }
        downloading = true
        defer { downloading = false }
        var selected = dives
        if !options.fingerprint.isEmpty, let index = selected.firstIndex(where: { $0.fingerprint == options.fingerprint }) {
            selected = Array(selected.prefix(index))
        }
        if let limit = options.limit { selected = Array(selected.prefix(limit)) }
        var result: [DiveLog] = []
        progress?(.init(current: 0, maximum: UInt32(selected.count), downloadedDives: 0))
        for dive in selected {
            if let failureAfterDives, result.count >= failureAfterDives { throw DiveComputerError("Simulated download failure") }
            try await Task.sleep(nanoseconds: min(delayMilliseconds, 60_000) * 1_000_000)
            try checkOpen()
            result.append(dive)
            progress?(.init(current: UInt32(result.count), maximum: UInt32(selected.count), downloadedDives: result.count))
        }
        try checkOpen()
        return .init(descriptor: descriptor, deviceInfo: .init(model: descriptor.model, firmware: 0, serial: 123456), dives: result,
            limitReached: options.limit.map { result.count >= $0 } ?? false)
    }

    public func close() async { closed = true }

    private func checkOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw DiveComputerError("Device is closed") }
    }
}

public struct DiveComputerDiscovery: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let rssi: Int
    public let isDummy: Bool

    public init(id: UUID, name: String, rssi: Int, isDummy: Bool = false) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.isDummy = isDummy
    }
}

@MainActor
public protocol DiveComputerTransport: AnyObject {
    func scan(timeout: TimeInterval) async throws -> [DiveComputerDiscovery]
    func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor) async throws -> any DiveComputerDevice
}

/// Inject in place of CoreBluetoothDiveComputerTransport to test discovery and
/// downloading without Bluetooth authorization, hardware, or an app entitlement.
@MainActor
public final class DummyDiveComputerTransport: DiveComputerTransport {
    public static let deviceID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let makeDevice: (DiveComputerDescriptor) throws -> any DiveComputerDevice

    public init(makeDevice: @escaping (DiveComputerDescriptor) throws -> any DiveComputerDevice = {
        try DummyDiveComputer(descriptor: $0)
    }) { self.makeDevice = makeDevice }

    public func scan(timeout: TimeInterval = 10) async throws -> [DiveComputerDiscovery] {
        guard timeout.isFinite, timeout > 0 else { throw DiveComputerError("Scan timeout must be positive") }
        try Task.checkCancellation()
        return [.init(id: Self.deviceID, name: "Dummy Teric", rssi: -42, isDummy: true)]
    }

    public func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor) async throws -> any DiveComputerDevice {
        try Task.checkCancellation()
        guard discovery.isDummy, discovery.id == Self.deviceID else { throw DiveComputerError("Unknown dummy device") }
        return try makeDevice(descriptor)
    }
}
