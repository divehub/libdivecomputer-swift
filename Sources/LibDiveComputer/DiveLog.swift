import Foundation

/// One dive as recorded by a dive computer, in Swift units: seconds, meters,
/// bar, degrees Celsius, and gas fractions (0...1). Every value a computer may
/// not record is optional. `rawData` keeps the original bytes; decode them
/// again with `DiveLog.decode(rawData:source:fingerprint:)`.
public struct DiveLog: Codable, Hashable, Sendable {
    /// The format of `rawData` and the parser that produced this log.
    public var source: DiveLogSource
    /// Opaque bytes identifying the dive on its computer; persist for incremental sync.
    public var fingerprint: Data
    public var rawData: Data
    public var dateTime: DiveDateTime?
    public var duration: TimeInterval?
    public var maxDepthMeters: Double?
    public var averageDepthMeters: Double?
    public var mode: DiveMode?
    public var decoModel: DecoModel?
    /// Where the dive started, when the computer has GPS.
    public var location: DiveLocation?
    /// Where the diver surfaced, when the computer recorded it (Garmin does).
    public var endLocation: DiveLocation?
    public var salinity: DiveSalinity?
    public var atmosphericPressureBar: Double?
    public var temperatures: DiveTemperatures?
    public var gasMixes: [DiveGasMix]
    public var tanks: [DiveTank]
    /// Ordered by `time`.
    public var samples: [DiveSample]

    public init(
        source: DiveLogSource, fingerprint: Data = Data(), rawData: Data = Data(),
        dateTime: DiveDateTime? = nil, duration: TimeInterval? = nil,
        maxDepthMeters: Double? = nil, averageDepthMeters: Double? = nil, mode: DiveMode? = nil,
        decoModel: DecoModel? = nil, location: DiveLocation? = nil, salinity: DiveSalinity? = nil,
        atmosphericPressureBar: Double? = nil, temperatures: DiveTemperatures? = nil,
        gasMixes: [DiveGasMix] = [], tanks: [DiveTank] = [], samples: [DiveSample] = [],
        endLocation: DiveLocation? = nil
    ) {
        self.source = source
        self.fingerprint = fingerprint
        self.rawData = rawData
        self.dateTime = dateTime
        self.duration = duration
        self.maxDepthMeters = maxDepthMeters
        self.averageDepthMeters = averageDepthMeters
        self.mode = mode
        self.decoModel = decoModel
        self.location = location
        self.endLocation = endLocation
        self.salinity = salinity
        self.atmosphericPressureBar = atmosphericPressureBar
        self.temperatures = temperatures
        self.gasMixes = gasMixes
        self.tanks = tanks
        self.samples = samples
    }
}

public enum DiveLogSource: Codable, Hashable, Sendable {
    /// Bytes from a libdivecomputer download, decoded with this descriptor.
    case libdivecomputer(DiveComputerDescriptor)
    /// A Garmin activity file.
    case garminFIT

    /// A file extension for saving `rawData` as is.
    public var fileExtension: String {
        switch self {
        case .libdivecomputer: "bin"
        case .garminFIT: "fit"
        }
    }
}

/// A wall-clock date with an optional UTC offset. Unknown time zones stay unknown.
public struct DiveDateTime: Codable, Hashable, Sendable {
    public var year: Int
    public var month: Int
    public var day: Int
    public var hour: Int
    public var minute: Int
    public var second: Int
    public var timezoneOffsetSeconds: Int?

    public init(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
                timezoneOffsetSeconds: Int? = nil) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.timezoneOffsetSeconds = timezoneOffsetSeconds
    }

    /// The wall-clock time of `date` in `timeZone`, including that zone's UTC offset
    /// (daylight saving time included) at that instant.
    public init(date: Date, timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1,
                  hour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0,
                  timezoneOffsetSeconds: timeZone.secondsFromGMT(for: date))
    }
}

public enum DiveMode: String, Codable, Hashable, Sendable {
    case freedive, gauge, openCircuit, closedCircuit, semiClosed
}

public enum GasUsage: String, CaseIterable, Hashable, Sendable {
    case none, oxygen, diluent, sidemount
}

public struct DiveGasMix: Codable, Hashable, Sendable {
    public var oxygen: Double
    public var helium: Double
    public var usage: GasUsage
    public var nitrogen: Double { max(0, 1 - oxygen - helium) }

    public init(oxygen: Double, helium: Double = 0, usage: GasUsage = .none) {
        self.oxygen = oxygen
        self.helium = helium
        self.usage = usage
    }
}

public struct DiveTank: Codable, Hashable, Sendable {
    /// Index into `DiveLog.gasMixes`.
    public var gasMixIndex: Int?
    /// Water capacity.
    public var volumeLiters: Double?
    public var workingPressureBar: Double?
    public var beginPressureBar: Double?
    public var endPressureBar: Double?
    public var usage: GasUsage

    public init(gasMixIndex: Int? = nil, volumeLiters: Double? = nil, workingPressureBar: Double? = nil,
                beginPressureBar: Double? = nil, endPressureBar: Double? = nil, usage: GasUsage = .none) {
        self.gasMixIndex = gasMixIndex
        self.volumeLiters = volumeLiters
        self.workingPressureBar = workingPressureBar
        self.beginPressureBar = beginPressureBar
        self.endPressureBar = endPressureBar
        self.usage = usage
    }
}

public enum DecoAlgorithm: String, Codable, Hashable, Sendable {
    case buhlmann, vpm, rgbm, dciem
}

public struct DecoModel: Codable, Hashable, Sendable {
    public var algorithm: DecoAlgorithm
    /// 0 is neutral, positive is more conservative. Nil when not reported.
    public var conservatism: Int?
    public var gradientFactorLow: Int?
    public var gradientFactorHigh: Int?

    public init(algorithm: DecoAlgorithm, conservatism: Int? = nil,
                gradientFactorLow: Int? = nil, gradientFactorHigh: Int? = nil) {
        self.algorithm = algorithm
        self.conservatism = conservatism
        self.gradientFactorLow = gradientFactorLow
        self.gradientFactorHigh = gradientFactorHigh
    }
}

public struct DiveLocation: Codable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitudeMeters: Double?

    public init(latitude: Double, longitude: Double, altitudeMeters: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters
    }
}

public enum WaterType: String, Codable, Hashable, Sendable {
    case fresh, salt
}

public struct DiveSalinity: Codable, Hashable, Sendable {
    public var water: WaterType
    public var densityKilogramsPerCubicMeter: Double?

    public init(water: WaterType, densityKilogramsPerCubicMeter: Double? = nil) {
        self.water = water
        self.densityKilogramsPerCubicMeter = densityKilogramsPerCubicMeter
    }
}

public struct DiveTemperatures: Codable, Hashable, Sendable {
    public var surfaceCelsius: Double?
    public var minimumCelsius: Double?
    public var maximumCelsius: Double?

    public init(surfaceCelsius: Double? = nil, minimumCelsius: Double? = nil, maximumCelsius: Double? = nil) {
        self.surfaceCelsius = surfaceCelsius
        self.minimumCelsius = minimumCelsius
        self.maximumCelsius = maximumCelsius
    }
}

public struct DiveSample: Codable, Hashable, Sendable {
    /// Seconds since the start of the dive.
    public var time: TimeInterval
    public var depthMeters: Double?
    public var temperatureCelsius: Double?
    public var pressures: [DivePressureSample]
    /// Index into `DiveLog.gasMixes` of the gas breathed from this sample on.
    public var gasMixIndex: Int?
    /// The circuit in use when it differs over the dive, such as a bailout.
    public var mode: DiveMode?
    public var setpoint: Double?
    public var ppo2: [DivePPO2Sample]
    /// Central nervous system oxygen toxicity as a fraction (1 is 100%).
    public var cns: Double?
    public var deco: DiveDecoStatus?
    public var timeToSurface: TimeInterval?
    public var remainingBottomTime: TimeInterval?
    public var heartRate: Int?
    public var bearingDegrees: Int?
    public var location: DiveLocation?
    public var events: [DiveEvent]

    public init(
        time: TimeInterval, depthMeters: Double? = nil, temperatureCelsius: Double? = nil,
        pressures: [DivePressureSample] = [], gasMixIndex: Int? = nil, mode: DiveMode? = nil,
        setpoint: Double? = nil, ppo2: [DivePPO2Sample] = [], cns: Double? = nil,
        deco: DiveDecoStatus? = nil, timeToSurface: TimeInterval? = nil,
        remainingBottomTime: TimeInterval? = nil, heartRate: Int? = nil, bearingDegrees: Int? = nil,
        location: DiveLocation? = nil, events: [DiveEvent] = []
    ) {
        self.time = time
        self.depthMeters = depthMeters
        self.temperatureCelsius = temperatureCelsius
        self.pressures = pressures
        self.gasMixIndex = gasMixIndex
        self.mode = mode
        self.setpoint = setpoint
        self.ppo2 = ppo2
        self.cns = cns
        self.deco = deco
        self.timeToSurface = timeToSurface
        self.remainingBottomTime = remainingBottomTime
        self.heartRate = heartRate
        self.bearingDegrees = bearingDegrees
        self.location = location
        self.events = events
    }
}

public struct DivePressureSample: Codable, Hashable, Sendable {
    /// Index into `DiveLog.tanks`.
    public var tankIndex: Int
    public var pressureBar: Double

    public init(tankIndex: Int, pressureBar: Double) {
        self.tankIndex = tankIndex
        self.pressureBar = pressureBar
    }
}

public struct DivePPO2Sample: Codable, Hashable, Sendable {
    /// The oxygen sensor; nil for a value the computer derived (such as a voted average).
    public var sensor: Int?
    public var bar: Double

    public init(sensor: Int?, bar: Double) {
        self.sensor = sensor
        self.bar = bar
    }
}

public enum DecoKind: String, CaseIterable, Hashable, Sendable {
    /// `time` is the no-decompression limit.
    case noDecompression
    case safetyStop, decoStop, deepStop
}

public struct DiveDecoStatus: Codable, Hashable, Sendable {
    public var kind: DecoKind
    /// Depth of the next stop; 0 within the no-decompression limit.
    public var depthMeters: Double?
    /// Stop time, or the remaining no-decompression time.
    public var time: TimeInterval?

    public init(kind: DecoKind, depthMeters: Double? = nil, time: TimeInterval? = nil) {
        self.kind = kind
        self.depthMeters = depthMeters
        self.time = time
    }
}

public struct DiveEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case decoStop, remainingBottomTime, ascent, ceiling, workload, transmitter, violation
        case bookmark, surface, safetyStop, safetyStopVoluntary, safetyStopMandatory, deepStop
        case ceilingSafetyStop, diveTime, maxDepth, oxygenLoading, ppo2, airTime, rgbm
        case tissueLevel, gasChange, heading
        /// An event the parser reports without a specific meaning.
        case other
    }

    public enum Phase: String, Codable, Hashable, Sendable {
        case begin, end
    }

    public var kind: Kind
    /// Nil for a momentary event.
    public var phase: Phase?
    /// The event's value as reported; its meaning depends on the kind and computer.
    public var value: Int?

    public init(kind: Kind, phase: Phase? = nil, value: Int? = nil) {
        self.kind = kind
        self.phase = phase
        self.value = value
    }
}

// Earlier versions encoded usage and deco kinds as libdivecomputer's integer
// enums, and apps persisted those values. Decode either form; encode names.
extension GasUsage: Codable {
    public init(from decoder: Decoder) throws { self = try decodeAllowingLegacyIndex(decoder) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension DecoKind: Codable {
    public init(from decoder: Decoder) throws { self = try decodeAllowingLegacyIndex(decoder) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// `allCases` is in the C enum's order.
private func decodeAllowingLegacyIndex<T: RawRepresentable & CaseIterable>(_ decoder: Decoder) throws -> T
where T.RawValue == String, T.AllCases: RandomAccessCollection, T.AllCases.Index == Int {
    let container = try decoder.singleValueContainer()
    if let index = try? container.decode(Int.self) {
        guard T.allCases.indices.contains(index) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown \(T.self) value \(index)")
        }
        return T.allCases[index]
    }
    let name = try container.decode(String.self)
    guard let value = T(rawValue: name) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown \(T.self) '\(name)'")
    }
    return value
}

extension DiveLog {
    /// Decodes stored raw bytes again, for example after a parser gains fields.
    /// Pass the stored fingerprint; nil lets a Garmin file derive its own.
    public static func decode(rawData: Data, source: DiveLogSource, fingerprint: Data? = nil) throws -> DiveLog {
        switch source {
        case .libdivecomputer(let descriptor):
            return try DiveLogParser.parse(data: rawData, descriptor: descriptor, fingerprint: fingerprint ?? Data())
        case .garminFIT:
            #if canImport(ObjcFIT) && canImport(SwiftFIT)
            return try GarminFITParser.parse(data: rawData, fingerprint: fingerprint)
            #else
            throw DiveComputerError(.unsupported, "Garmin FIT decoding requires an Apple platform")
            #endif
        }
    }
}
