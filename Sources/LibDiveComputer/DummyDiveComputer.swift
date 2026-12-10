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
    private let supportsTimeSync: Bool
    /// Clock values written by `syncTime`, oldest first.
    public private(set) var syncedTimes: [DiveDateTime] = []
    private var closed = false
    private var downloading = false

    public init(descriptor: DiveComputerDescriptor? = nil, fixtures: [DummyDiveFixture]? = nil,
                delayMilliseconds: UInt64 = 100, failureAfterDives: Int? = nil,
                supportsTimeSync: Bool = true) throws {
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
        self.supportsTimeSync = supportsTimeSync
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

    public func syncTime(to date: Date, timeZone: TimeZone) async throws {
        try checkOpen()
        guard !downloading else { throw DiveComputerError(.busy, "A device operation is already running") }
        guard supportsTimeSync else {
            throw DiveComputerError(.unsupported, "This dive computer does not support setting its clock")
        }
        syncedTimes.append(DiveDateTime(date: date, timeZone: timeZone))
    }

    public func close() async { closed = true }

    private func checkOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw DiveComputerError("Device is closed") }
    }
}
