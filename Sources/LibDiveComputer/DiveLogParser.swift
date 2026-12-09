import Foundation
import Clibdivecomputer

/// Converts the C parser's fields and samples to `DiveLog`. Raw bytes are
/// retained for reparsing fields not yet exposed by the Swift model.
public enum DiveLogParser {
    public static func parse(data: Data, descriptor: DiveComputerDescriptor, fingerprint: Data = Data()) throws -> DiveLog {
        try descriptor.withPointer { descriptorPointer in
            // Keep the input pointer alive until the C parser has been destroyed.
            try data.withUnsafeBytes { bytes in
                var parser: OpaquePointer?
                try checkDC(dc_parser_new2(&parser, nil, descriptorPointer,
                    bytes.bindMemory(to: UInt8.self).baseAddress, data.count), "Create parser")
                defer { dc_parser_destroy(parser) }
                return try parse(parser: parser, data: data, descriptor: descriptor, fingerprint: fingerprint)
            }
        }
    }

    static func parse(parser: OpaquePointer?, data: Data, descriptor: DiveComputerDescriptor,
                      fingerprint: Data) throws -> DiveLog {
        let collector = SampleCollector()
        try checkDC(dc_parser_samples_foreach(parser, { type, value, userdata in
            guard let value, let userdata else { return }
            Unmanaged<SampleCollector>.fromOpaque(userdata).takeUnretainedValue().append(type, value.pointee)
        }, Unmanaged.passUnretained(collector).toOpaque()), "Parse samples")

        var datetime = dc_datetime_t()
        let dateStatus = dc_parser_get_datetime(parser, &datetime)
        if dateStatus != DC_STATUS_UNSUPPORTED { try checkDC(dateStatus, "Parse date") }
        let date: DiveDateTime? = dateStatus == DC_STATUS_UNSUPPORTED ? nil : .init(
            year: Int(datetime.year), month: Int(datetime.month), day: Int(datetime.day),
            hour: Int(datetime.hour), minute: Int(datetime.minute), second: Int(datetime.second),
            timezoneOffsetSeconds: datetime.timezone == Int32.min ? nil : Int(datetime.timezone))

        let gasCount: UInt32 = try field(parser, DC_FIELD_GASMIX_COUNT, initial: UInt32(0)) ?? 0
        let gases = try (0..<gasCount).map { index -> DiveGasMix in
            var gas = dc_gasmix_t()
            try checkDC(dc_parser_get_field(parser, DC_FIELD_GASMIX, index, &gas), "Parse gas")
            return .init(oxygen: gas.oxygen, helium: gas.helium, usage: usage(gas.usage))
        }
        let tankCount: UInt32 = try field(parser, DC_FIELD_TANK_COUNT, initial: UInt32(0)) ?? 0
        let tanks = try (0..<tankCount).map { index -> DiveTank in
            var tank = dc_tank_t()
            try checkDC(dc_parser_get_field(parser, DC_FIELD_TANK, index, &tank), "Parse tank")
            // C reports 0 bar for pressures a computer did not record.
            let recorded = tank.beginpressure != 0 || tank.endpressure != 0
            return .init(gasMixIndex: tank.gasmix == DC_GASMIX_UNKNOWN ? nil : Int(tank.gasmix),
                volumeLiters: tank.type == DC_TANKVOLUME_NONE ? nil : tank.volume,
                workingPressureBar: tank.workpressure == 0 ? nil : tank.workpressure,
                beginPressureBar: recorded ? tank.beginpressure : nil,
                endPressureBar: recorded ? tank.endpressure : nil, usage: usage(tank.usage))
        }

        let temperatures = DiveTemperatures(
            surfaceCelsius: try field(parser, DC_FIELD_TEMPERATURE_SURFACE, initial: Double(0)),
            minimumCelsius: try field(parser, DC_FIELD_TEMPERATURE_MINIMUM, initial: Double(0)),
            maximumCelsius: try field(parser, DC_FIELD_TEMPERATURE_MAXIMUM, initial: Double(0)))
        let duration: UInt32? = try field(parser, DC_FIELD_DIVETIME, initial: UInt32(0))
        return try DiveLog(
            source: .libdivecomputer(descriptor), fingerprint: fingerprint, rawData: data, dateTime: date,
            duration: duration.map(TimeInterval.init),
            maxDepthMeters: field(parser, DC_FIELD_MAXDEPTH, initial: Double(0)),
            averageDepthMeters: field(parser, DC_FIELD_AVGDEPTH, initial: Double(0)),
            mode: mode(parser), decoModel: decoModel(parser), location: location(parser),
            salinity: salinity(parser),
            atmosphericPressureBar: field(parser, DC_FIELD_ATMOSPHERIC, initial: Double(0)),
            temperatures: temperatures == DiveTemperatures() ? nil : temperatures,
            gasMixes: gases, tanks: tanks, samples: collector.samples)
    }

    private static func usage(_ value: dc_usage_t) -> GasUsage {
        switch value {
        case DC_USAGE_OXYGEN: .oxygen
        case DC_USAGE_DILUENT: .diluent
        case DC_USAGE_SIDEMOUNT: .sidemount
        default: .none
        }
    }

    private static func mode(_ parser: OpaquePointer?) throws -> DiveMode? {
        var value = DC_DIVEMODE_OC
        guard try get(parser, DC_FIELD_DIVEMODE, &value, "dive mode") else { return nil }
        return mode(value)
    }

    private static func mode(_ value: dc_divemode_t) -> DiveMode? {
        switch value {
        case DC_DIVEMODE_FREEDIVE: .freedive
        case DC_DIVEMODE_GAUGE: .gauge
        case DC_DIVEMODE_OC: .openCircuit
        case DC_DIVEMODE_CCR: .closedCircuit
        case DC_DIVEMODE_SCR: .semiClosed
        default: nil
        }
    }

    private static func decoModel(_ parser: OpaquePointer?) throws -> DecoModel? {
        var value = dc_decomodel_t()
        guard try get(parser, DC_FIELD_DECOMODEL, &value, "deco model") else { return nil }
        let algorithm: DecoAlgorithm
        switch value.type {
        case DC_DECOMODEL_BUHLMANN: algorithm = .buhlmann
        case DC_DECOMODEL_VPM: algorithm = .vpm
        case DC_DECOMODEL_RGBM: algorithm = .rgbm
        case DC_DECOMODEL_DCIEM: algorithm = .dciem
        default: return nil
        }
        // C reports 0/0 when gradient factors are in use but unknown.
        let gf = value.params.gf
        let known = algorithm == .buhlmann && (gf.low != 0 || gf.high != 0)
        return DecoModel(algorithm: algorithm, conservatism: Int(value.conservatism),
                         gradientFactorLow: known ? Int(gf.low) : nil,
                         gradientFactorHigh: known ? Int(gf.high) : nil)
    }

    private static func location(_ parser: OpaquePointer?) throws -> DiveLocation? {
        var value = dc_location_t()
        guard try get(parser, DC_FIELD_LOCATION, &value, "location") else { return nil }
        return DiveLocation(value)
    }

    private static func salinity(_ parser: OpaquePointer?) throws -> DiveSalinity? {
        var value = dc_salinity_t()
        guard try get(parser, DC_FIELD_SALINITY, &value, "salinity") else { return nil }
        return DiveSalinity(water: value.type == DC_WATER_FRESH ? .fresh : .salt,
                            densityKilogramsPerCubicMeter: value.density > 0 ? value.density : nil)
    }

    /// False when the parser does not report the field.
    private static func get<T>(_ parser: OpaquePointer?, _ field: dc_field_type_t, _ value: inout T,
                               _ name: String) throws -> Bool {
        let status = withUnsafeMutablePointer(to: &value) { dc_parser_get_field(parser, field, 0, $0) }
        if status == DC_STATUS_UNSUPPORTED { return false }
        try checkDC(status, "Parse \(name)")
        return true
    }

    private static func field(_ parser: OpaquePointer?, _ field: dc_field_type_t, initial: UInt32) throws -> UInt32? {
        var value = initial
        return try get(parser, field, &value, "field \(field.rawValue)") ? value : nil
    }

    private static func field(_ parser: OpaquePointer?, _ field: dc_field_type_t, initial: Double) throws -> Double? {
        var value = initial
        return try get(parser, field, &value, "field \(field.rawValue)") ? value : nil
    }
}

extension DiveLocation {
    init(_ value: dc_location_t) {
        self.init(latitude: value.latitude, longitude: value.longitude,
                  altitudeMeters: value.altitude == 0 ? nil : value.altitude)
    }
}

private final class SampleCollector {
    var samples: [DiveSample] = []

    func append(_ type: dc_sample_type_t, _ value: dc_sample_value_t) {
        if type == DC_SAMPLE_TIME {
            samples.append(DiveSample(time: TimeInterval(value.time) / 1000))
            return
        }
        guard !samples.isEmpty else { return }
        let index = samples.count - 1
        switch type {
        case DC_SAMPLE_DEPTH: samples[index].depthMeters = value.depth
        case DC_SAMPLE_TEMPERATURE: samples[index].temperatureCelsius = value.temperature
        case DC_SAMPLE_PRESSURE:
            samples[index].pressures.append(.init(tankIndex: Int(value.pressure.tank), pressureBar: value.pressure.value))
        case DC_SAMPLE_GASMIX: samples[index].gasMixIndex = Int(value.gasmix)
        case DC_SAMPLE_SETPOINT: samples[index].setpoint = value.setpoint
        case DC_SAMPLE_PPO2:
            let sensor = value.ppo2.sensor
            samples[index].ppo2.append(.init(sensor: sensor == DC_SENSOR_NONE ? nil : Int(sensor), bar: value.ppo2.value))
        case DC_SAMPLE_CNS: samples[index].cns = value.cns
        case DC_SAMPLE_DECO:
            let kinds: [DecoKind] = DecoKind.allCases
            let kind = kinds.indices.contains(Int(value.deco.type)) ? kinds[Int(value.deco.type)] : .decoStop
            samples[index].deco = .init(kind: kind, depthMeters: value.deco.depth,
                                        time: TimeInterval(value.deco.time))
            // C reports 0 when the computer does not record time to surface.
            if value.deco.tts != 0 { samples[index].timeToSurface = TimeInterval(value.deco.tts) }
        case DC_SAMPLE_RBT: samples[index].remainingBottomTime = TimeInterval(value.rbt) * 60
        case DC_SAMPLE_HEARTBEAT: samples[index].heartRate = Int(value.heartbeat)
        case DC_SAMPLE_BEARING: samples[index].bearingDegrees = Int(value.bearing)
        case DC_SAMPLE_LOCATION: samples[index].location = DiveLocation(value.location)
        case DC_SAMPLE_EVENT:
            guard let event = Self.event(value) else { return }
            samples[index].events.append(event)
        default: break
        }
    }

    private static func event(_ value: dc_sample_value_t) -> DiveEvent? {
        let kind: DiveEvent.Kind
        switch parser_sample_event_t(value.event.type) {
        case SAMPLE_EVENT_NONE: return nil
        case SAMPLE_EVENT_DECOSTOP: kind = .decoStop
        case SAMPLE_EVENT_RBT: kind = .remainingBottomTime
        case SAMPLE_EVENT_ASCENT: kind = .ascent
        case SAMPLE_EVENT_CEILING: kind = .ceiling
        case SAMPLE_EVENT_WORKLOAD: kind = .workload
        case SAMPLE_EVENT_TRANSMITTER: kind = .transmitter
        case SAMPLE_EVENT_VIOLATION: kind = .violation
        case SAMPLE_EVENT_BOOKMARK: kind = .bookmark
        case SAMPLE_EVENT_SURFACE: kind = .surface
        case SAMPLE_EVENT_SAFETYSTOP: kind = .safetyStop
        case SAMPLE_EVENT_GASCHANGE, SAMPLE_EVENT_GASCHANGE2: kind = .gasChange
        case SAMPLE_EVENT_SAFETYSTOP_VOLUNTARY: kind = .safetyStopVoluntary
        case SAMPLE_EVENT_SAFETYSTOP_MANDATORY: kind = .safetyStopMandatory
        case SAMPLE_EVENT_DEEPSTOP: kind = .deepStop
        case SAMPLE_EVENT_CEILING_SAFETYSTOP: kind = .ceilingSafetyStop
        case SAMPLE_EVENT_DIVETIME: kind = .diveTime
        case SAMPLE_EVENT_MAXDEPTH: kind = .maxDepth
        case SAMPLE_EVENT_OLF: kind = .oxygenLoading
        case SAMPLE_EVENT_PO2: kind = .ppo2
        case SAMPLE_EVENT_AIRTIME: kind = .airTime
        case SAMPLE_EVENT_RGBM: kind = .rgbm
        case SAMPLE_EVENT_HEADING: kind = .heading
        case SAMPLE_EVENT_TISSUELEVEL: kind = .tissueLevel
        default: kind = .other // Includes SAMPLE_EVENT_FLOOR, the C "unknown" event.
        }
        let flags = value.event.flags
        let phase: DiveEvent.Phase? = flags & SAMPLE_FLAGS_BEGIN.rawValue != 0 ? .begin
            : flags & SAMPLE_FLAGS_END.rawValue != 0 ? .end : nil
        return DiveEvent(kind: kind, phase: phase, value: value.event.value == 0 ? nil : Int(value.event.value))
    }
}
