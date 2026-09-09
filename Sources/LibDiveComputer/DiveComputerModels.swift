import Foundation
import Clibdivecomputer

public struct DiveComputerError: Error, LocalizedError, Sendable, Equatable {
    public enum Code: String, Sendable, Codable {
        case invalidArgument, busy, ambiguousDevice, unsupportedProfile, disconnected
        case setupTimeout, notReady, protocolFailure, cancelled, other
    }
    public let code: Code
    public let message: String
    public init(_ message: String) { self.code = .other; self.message = message }
    public init(_ code: Code, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

func checkDC(_ status: dc_status_t, _ operation: String) throws {
    guard status == DC_STATUS_SUCCESS else {
        throw DiveComputerError(status == DC_STATUS_NODEVICE ? .disconnected : .protocolFailure, "\(operation): \(dcStatusDescription(status)) (\(status.rawValue))")
    }
}

private func dcStatusDescription(_ status: dc_status_t) -> String {
    switch status {
    case DC_STATUS_UNSUPPORTED: return "unsupported"
    case DC_STATUS_INVALIDARGS: return "invalid arguments"
    case DC_STATUS_NOMEMORY: return "out of memory"
    case DC_STATUS_NODEVICE: return "device disconnected"
    case DC_STATUS_NOACCESS: return "access denied"
    case DC_STATUS_IO: return "I/O error"
    case DC_STATUS_TIMEOUT: return "timeout"
    case DC_STATUS_PROTOCOL: return "protocol error"
    case DC_STATUS_DATAFORMAT: return "invalid data"
    case DC_STATUS_CANCELLED: return "cancelled"
    default: return "status \(status.rawValue)"
    }
}

public struct DiveComputerDescriptor: Hashable, Codable, Sendable {
    public let vendor: String
    public let product: String
    public let family: UInt32
    public let model: UInt32
    public let transports: UInt32

    public var supportsBLE: Bool { transports & DC_TRANSPORT_BLE.rawValue != 0 }

    /// Descriptors come from the linked C library, keeping model support in one place.
    public static func all() throws -> [Self] {
        var iterator: OpaquePointer?
        try checkDC(dc_descriptor_iterator_new(&iterator, nil), "List descriptors")
        defer { dc_iterator_free(iterator) }
        var result: [Self] = []
        while true {
            var pointer: OpaquePointer?
            let status = dc_iterator_next(iterator, &pointer)
            if status == DC_STATUS_DONE { break }
            try checkDC(status, "Read descriptor")
            guard let pointer else { throw DiveComputerError("Missing descriptor") }
            defer { dc_descriptor_free(pointer) }
            result.append(Self(
                vendor: String(cString: dc_descriptor_get_vendor(pointer)),
                product: String(cString: dc_descriptor_get_product(pointer)),
                family: dc_descriptor_get_type(pointer).rawValue,
                model: dc_descriptor_get_model(pointer),
                transports: dc_descriptor_get_transports(pointer)
            ))
        }
        return result
    }

    public static func shearwater(product: String) throws -> Self {
        guard let result = try all().first(where: {
            $0.vendor == "Shearwater" && $0.product.caseInsensitiveCompare(product) == .orderedSame
        }) else { throw DiveComputerError("Unknown Shearwater product '\(product)'; run dctool list-shearwater") }
        return result
    }

    func withPointer<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var iterator: OpaquePointer?
        try checkDC(dc_descriptor_iterator_new(&iterator, nil), "List descriptors")
        defer { dc_iterator_free(iterator) }
        while true {
            var pointer: OpaquePointer?
            let status = dc_iterator_next(iterator, &pointer)
            if status == DC_STATUS_DONE { break }
            try checkDC(status, "Read descriptor")
            guard let pointer else { continue }
            defer { dc_descriptor_free(pointer) }
            if dc_descriptor_get_type(pointer).rawValue == family,
               dc_descriptor_get_model(pointer) == model,
               String(cString: dc_descriptor_get_vendor(pointer)) == vendor,
               String(cString: dc_descriptor_get_product(pointer)) == product {
                return try body(pointer)
            }
        }
        throw DiveComputerError("Descriptor is unavailable in the linked C library")
    }
}

/// A wall-clock date with an optional UTC offset. Unknown time zones stay unknown.
public struct DiveDateTime: Codable, Equatable, Sendable {
    public var year: Int
    public var month: Int
    public var day: Int
    public var hour: Int
    public var minute: Int
    public var second: Int
    public var timezoneOffsetSeconds: Int?
}

public struct DiveGasMix: Codable, Equatable, Sendable {
    public var oxygen: Double
    public var helium: Double
    public var nitrogen: Double
    public var usage: UInt32
}

public struct DiveTank: Codable, Equatable, Sendable {
    public var gasMixIndex: UInt32?
    public var volumeLiters: Double?
    public var workingPressureBar: Double?
    public var beginPressureBar: Double
    public var endPressureBar: Double
    public var usage: UInt32
}

public struct DivePressureSample: Codable, Equatable, Sendable {
    public var tankIndex: UInt32
    public var pressureBar: Double
}

public struct DiveSample: Codable, Equatable, Sendable {
    public var timeMilliseconds: UInt32
    public var depthMeters: Double?
    public var temperatureCelsius: Double?
    public var pressures: [DivePressureSample] = []
    public var gasMixIndex: UInt32?
    public var setpoint: Double?
    public var cns: Double?
    public var decoType: UInt32?
    public var decoDepthMeters: Double?
    public var decoTimeSeconds: UInt32?
    public var timeToSurfaceSeconds: UInt32?
}

public enum DiveMode: String, Codable, Equatable, Sendable {
    case freedive, gauge, openCircuit, closedCircuit, semiClosed
}

public struct DiveLog: Codable, Equatable, Sendable {
    /// Opaque bytes supplied by the C download callback; persist for incremental sync.
    public var fingerprint: Data
    public var rawData: Data
    public var dateTime: DiveDateTime?
    public var durationSeconds: UInt32?
    public var maxDepthMeters: Double?
    public var averageDepthMeters: Double?
    public var gasMixes: [DiveGasMix]
    public var tanks: [DiveTank]
    public var samples: [DiveSample]
    /// Nil when the C parser does not report a mode. Older JSON remains decodable.
    public var mode: DiveMode? = nil
}

public struct DiveComputerInfo: Codable, Equatable, Sendable {
    public var model: UInt32
    public var firmware: UInt32
    public var serial: UInt32

    public init(model: UInt32, firmware: UInt32, serial: UInt32) {
        self.model = model
        self.firmware = firmware
        self.serial = serial
    }
}

public struct DiveDownload: Codable, Equatable, Sendable {
    public var descriptor: DiveComputerDescriptor
    public var deviceInfo: DiveComputerInfo?
    /// Newest to oldest, as supplied by libdivecomputer.
    public var dives: [DiveLog]
    /// A limit stopped enumeration. Older dives may remain; do not treat the
    /// newest fingerprint as a complete-history sync checkpoint in this case.
    public var limitReached: Bool

    public init(descriptor: DiveComputerDescriptor, deviceInfo: DiveComputerInfo? = nil,
                dives: [DiveLog], limitReached: Bool = false) {
        self.descriptor = descriptor
        self.deviceInfo = deviceInfo
        self.dives = dives
        self.limitReached = limitReached
    }

    public var latestFingerprint: Data? { dives.first?.fingerprint }
}

public struct DiveDownloadOptions: Sendable {
    public var fingerprint: Data
    public var limit: Int?

    public init(fingerprint: Data = Data(), limit: Int? = nil) {
        self.fingerprint = fingerprint
        self.limit = limit
    }

    func validate() throws {
        if let limit, limit <= 0 { throw DiveComputerError("Download limit must be positive") }
    }
}

public struct DiveDownloadProgress: Sendable {
    public var current: UInt32
    public var maximum: UInt32
    public var downloadedDives: Int

    public init(current: UInt32, maximum: UInt32, downloadedDives: Int) {
        self.current = current
        self.maximum = maximum
        self.downloadedDives = downloadedDives
    }
}

/// Real and dummy devices share this interface. Callbacks run on a worker queue;
/// dispatch to MainActor before updating app UI. C owns the wire protocol and parser.
public protocol DiveComputerDevice: AnyObject, Sendable {
    var descriptor: DiveComputerDescriptor { get }
    func download(
        options: DiveDownloadOptions,
        progress: (@Sendable (DiveDownloadProgress) -> Void)?
    ) async throws -> DiveDownload
    func close() async
}

public extension DiveComputerDevice {
    func download(options: DiveDownloadOptions = .init()) async throws -> DiveDownload {
        try await download(options: options, progress: nil)
    }
}

public extension Data {
    var hexString: String { map { String(format: "%02X", $0) }.joined() }

    init(hexString: String) throws {
        var text = hexString
        if text.lowercased().hasPrefix("0x") { text = String(text.dropFirst(2)) }
        guard !text.isEmpty, text.utf8.count % 2 == 0,
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw DiveComputerError("Fingerprint must contain complete hexadecimal byte pairs")
        }
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 2)
            bytes.append(UInt8(text[index..<end], radix: 16)!)
            index = end
        }
        self.init(bytes)
    }
}
