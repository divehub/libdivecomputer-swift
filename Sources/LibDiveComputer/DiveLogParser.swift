import Foundation
import Clibdivecomputer

/// Converts public C parser fields to Swift values. Raw bytes are retained for
/// reparsing fields not yet exposed by the Swift model.
public enum DiveLogParser {
    public static func parse(data: Data, descriptor: DiveComputerDescriptor, fingerprint: Data = Data()) throws -> DiveLog {
        try descriptor.withPointer { descriptorPointer in
            // Keep the input pointer alive until the C parser has been destroyed.
            try data.withUnsafeBytes { bytes in
                var parser: OpaquePointer?
                try checkDC(dc_parser_new2(&parser, nil, descriptorPointer,
                    bytes.bindMemory(to: UInt8.self).baseAddress, data.count), "Create parser")
                defer { dc_parser_destroy(parser) }
                return try parse(parser: parser, data: data, fingerprint: fingerprint)
            }
        }
    }

    static func parse(parser: OpaquePointer?, data: Data, fingerprint: Data) throws -> DiveLog {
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
            return .init(oxygen: gas.oxygen, helium: gas.helium, nitrogen: gas.nitrogen, usage: gas.usage.rawValue)
        }
        let tankCount: UInt32 = try field(parser, DC_FIELD_TANK_COUNT, initial: UInt32(0)) ?? 0
        let tanks = try (0..<tankCount).map { index -> DiveTank in
            var tank = dc_tank_t()
            try checkDC(dc_parser_get_field(parser, DC_FIELD_TANK, index, &tank), "Parse tank")
            return .init(gasMixIndex: tank.gasmix == UInt32.max ? nil : tank.gasmix,
                volumeLiters: tank.type == DC_TANKVOLUME_NONE ? nil : tank.volume,
                workingPressureBar: tank.workpressure == 0 ? nil : tank.workpressure,
                beginPressureBar: tank.beginpressure, endPressureBar: tank.endpressure, usage: tank.usage.rawValue)
        }
        return try .init(fingerprint: fingerprint, rawData: data, dateTime: date,
            durationSeconds: field(parser, DC_FIELD_DIVETIME, initial: UInt32(0)),
            maxDepthMeters: field(parser, DC_FIELD_MAXDEPTH, initial: Double(0)),
            averageDepthMeters: field(parser, DC_FIELD_AVGDEPTH, initial: Double(0)),
            gasMixes: gases, tanks: tanks, samples: collector.samples, mode: mode(parser))
    }

    private static func mode(_ parser: OpaquePointer?) throws -> DiveMode? {
        var value = DC_DIVEMODE_OC
        let status = dc_parser_get_field(parser, DC_FIELD_DIVEMODE, 0, &value)
        if status == DC_STATUS_UNSUPPORTED { return nil }
        try checkDC(status, "Parse dive mode")
        switch value {
        case DC_DIVEMODE_FREEDIVE: return .freedive
        case DC_DIVEMODE_GAUGE: return .gauge
        case DC_DIVEMODE_OC: return .openCircuit
        case DC_DIVEMODE_CCR: return .closedCircuit
        case DC_DIVEMODE_SCR: return .semiClosed
        default: return nil
        }
    }

    private static func field(_ parser: OpaquePointer?, _ field: dc_field_type_t, initial: UInt32) throws -> UInt32? {
        var value = initial
        let status = dc_parser_get_field(parser, field, 0, &value)
        if status == DC_STATUS_UNSUPPORTED { return nil }
        try checkDC(status, "Parse field \(field.rawValue)")
        return value
    }

    private static func field(_ parser: OpaquePointer?, _ field: dc_field_type_t, initial: Double) throws -> Double? {
        var value = initial
        let status = dc_parser_get_field(parser, field, 0, &value)
        if status == DC_STATUS_UNSUPPORTED { return nil }
        try checkDC(status, "Parse field \(field.rawValue)")
        return value
    }

}

private final class SampleCollector {
    var samples: [DiveSample] = []

    func append(_ type: dc_sample_type_t, _ value: dc_sample_value_t) {
        if type == DC_SAMPLE_TIME {
            samples.append(DiveSample(timeMilliseconds: value.time))
            return
        }
        guard !samples.isEmpty else { return }
        let index = samples.count - 1
        switch type {
        case DC_SAMPLE_DEPTH: samples[index].depthMeters = value.depth
        case DC_SAMPLE_TEMPERATURE: samples[index].temperatureCelsius = value.temperature
        case DC_SAMPLE_PRESSURE:
            samples[index].pressures.append(.init(tankIndex: value.pressure.tank, pressureBar: value.pressure.value))
        case DC_SAMPLE_GASMIX: samples[index].gasMixIndex = value.gasmix
        case DC_SAMPLE_SETPOINT: samples[index].setpoint = value.setpoint
        case DC_SAMPLE_CNS: samples[index].cns = value.cns
        case DC_SAMPLE_DECO:
            samples[index].decoType = value.deco.type
            samples[index].decoDepthMeters = value.deco.depth
            samples[index].decoTimeSeconds = value.deco.time
            samples[index].timeToSurfaceSeconds = value.deco.tts
        default: break
        }
    }
}
