#if canImport(ObjcFIT) && canImport(SwiftFIT)
import Foundation
import ObjcFIT
import SwiftFIT

/// Decodes a Garmin Descent activity (.fit) into the same `DiveLog` model the C
/// parser produces. Upstream libdivecomputer has no Garmin driver, so this uses
/// Garmin's FIT SDK.
public enum GarminFITParser {
    /// `fingerprint` defaults to the FIT file ID: creation time then serial
    /// number, each 4 bytes big-endian. Empty when the file has no file ID.
    public static func parse(data: Data, fingerprint: Data? = nil) throws -> DiveLog {
        // The SDK decodes from a path only.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("garmin-\(UUID().uuidString).fit")
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        return try parse(messages: decode(url), rawData: data, fingerprint: fingerprint)
    }

    public static func parse(fileURL: URL, fingerprint: Data? = nil) throws -> DiveLog {
        let data = try Data(contentsOf: fileURL)
        return try parse(messages: decode(fileURL), rawData: data, fingerprint: fingerprint)
    }

    private static func decode(_ url: URL) throws -> FITMessages {
        let decoder = FITDecoder()
        let listener = FITListener()
        decoder.mesgDelegate = listener
        guard decoder.decodeFile(url.path) else {
            throw DiveComputerError("Garmin FIT: the file could not be decoded")
        }
        return listener.messages
    }

    /// Internal for tests that build messages without a file.
    static func parse(messages: FITMessages, rawData: Data, fingerprint: Data?) throws -> DiveLog {
        let records = messages.getRecordMesgs()
            .filter { $0.isTimestampValid() && $0.isDepthValid() }
            .sorted { $0.getTimestamp().timestamp < $1.getTimestamp().timestamp }
        guard let firstRecord = records.first else {
            throw DiveComputerError("Garmin FIT: the file contains no dive samples")
        }
        let session = messages.getSessionMesgs().first
        let summary = messages.getDiveSummaryMesgs().first { !$0.isReferenceMesgValid() || $0.getReferenceMesg() == FITMesgNumSession }
            ?? messages.getDiveSummaryMesgs().first
        let settings = messages.getDiveSettingsMesgs().first

        // Activity `timestamp` is when recording ended; use the session start.
        let start: FITDateTime = session.flatMap { $0.isStartTimeValid() ? $0.getStartTime().timestamp : nil }
            ?? firstRecord.getTimestamp().timestamp

        let gases = Gases(messages.getDiveGasMesgs())
        let mode = diveMode(session: session) ?? (gases.mixes.contains { $0.usage == .diluent } ? .closedCircuit : nil)
        let lowSetpoint = settings.flatMap { $0.isCcrLowSetpointValid() ? Double($0.getCcrLowSetpoint()) : nil }
        let highSetpoint = settings.flatMap { $0.isCcrHighSetpointValid() ? Double($0.getCcrHighSetpoint()) : nil }
        let events = Events(messages.getEventMesgs(), low: lowSetpoint, high: highSetpoint)

        // Gas switches apply from their timestamp on; Descents log one at the
        // start. Without it, the starting gas is known only for a loop
        // (its diluent) or a single gas. A later switch must not apply earlier.
        var gasIndex = startingGas(gases.mixes, mode: mode)
        var closedCircuit = mode == .closedCircuit || mode == .semiClosed
        var setpoint = lowSetpoint
        var gasCursor = 0, modeCursor = 0, setpointCursor = 0
        var samples: [DiveSample] = []
        samples.reserveCapacity(records.count)
        for record in records {
            let time = record.getTimestamp().timestamp
            while gasCursor < events.gasSwitches.count, events.gasSwitches[gasCursor].time <= time {
                gasIndex = gases.position[events.gasSwitches[gasCursor].value] ?? gasIndex
                gasCursor += 1
            }
            while modeCursor < events.circuitSwitches.count, events.circuitSwitches[modeCursor].time <= time {
                closedCircuit = events.circuitSwitches[modeCursor].value
                modeCursor += 1
            }
            while setpointCursor < events.setpoints.count, events.setpoints[setpointCursor].time <= time {
                setpoint = events.setpoints[setpointCursor].value
                setpointCursor += 1
            }

            var sample = DiveSample(time: TimeInterval(time >= start ? time - start : 0))
            sample.depthMeters = Double(record.getDepth())
            if record.isTemperatureValid() { sample.temperatureCelsius = Double(record.getTemperature()) }
            sample.gasMixIndex = gasIndex
            if mode == .closedCircuit || mode == .semiClosed {
                // Bailout to open circuit leaves no active setpoint.
                sample.mode = closedCircuit ? mode : .openCircuit
                sample.setpoint = closedCircuit ? setpoint : nil
            }
            if record.isPo2Valid() { sample.ppo2 = [DivePPO2Sample(sensor: nil, bar: Double(record.getPo2()))] }
            if record.isCnsLoadValid() { sample.cns = Double(record.getCnsLoad()) / 100 }
            let stopDepth = record.isNextStopDepthValid() ? Double(record.getNextStopDepth()) : 0
            if stopDepth > 0 {
                sample.deco = DiveDecoStatus(kind: .decoStop, depthMeters: stopDepth,
                    time: record.isNextStopTimeValid() ? TimeInterval(record.getNextStopTime()) : nil)
            } else if record.isNdlTimeValid() {
                sample.deco = DiveDecoStatus(kind: .noDecompression, depthMeters: 0, time: TimeInterval(record.getNdlTime()))
            }
            if record.isTimeToSurfaceValid() { sample.timeToSurface = TimeInterval(record.getTimeToSurface()) }
            if record.isHeartRateValid() { sample.heartRate = Int(record.getHeartRate()) }
            if record.isPositionLatValid(), record.isPositionLongValid() {
                sample.location = DiveLocation(latitude: degrees(record.getPositionLat()),
                                               longitude: degrees(record.getPositionLong()))
            }
            samples.append(sample)
        }

        let tanks = Tanks(updates: messages.getTankUpdateMesgs(), summaries: messages.getTankSummaryMesgs())
        for (tankIndex, updates) in tanks.updates.enumerated() {
            for update in updates {
                // Attach each pressure reading to the latest sample at or before it.
                let offset = TimeInterval(update.time >= start ? update.time - start : 0)
                let index = samples.lastIndex { $0.time <= offset } ?? 0
                samples[index].pressures.append(.init(tankIndex: tankIndex, pressureBar: update.value))
            }
        }

        let depths = samples.compactMap(\.depthMeters)
        let duration: Double? = session.flatMap { $0.isTotalTimerTimeValid() ? Double($0.getTotalTimerTime()) : nil }
            ?? records.last.map { Double($0.getTimestamp().timestamp - firstRecord.getTimestamp().timestamp) }
        let maxDepth = summary.flatMap { $0.isMaxDepthValid() ? Double($0.getMaxDepth()) : nil }
            ?? session.flatMap { $0.isMaxDepthValid() ? Double($0.getMaxDepth()) : nil } ?? depths.max()
        let averageDepth = summary.flatMap { $0.isAvgDepthValid() ? Double($0.getAvgDepth()) : nil }
            ?? session.flatMap { $0.isAvgDepthValid() ? Double($0.getAvgDepth()) : nil }
            ?? (depths.isEmpty ? nil : depths.reduce(0, +) / Double(depths.count))

        let temperatures = DiveTemperatures(
            minimumCelsius: session.flatMap { $0.isMinTemperatureValid() ? Double($0.getMinTemperature()) : nil },
            maximumCelsius: session.flatMap { $0.isMaxTemperatureValid() ? Double($0.getMaxTemperature()) : nil })

        return DiveLog(
            source: .garminFIT,
            fingerprint: fingerprint ?? defaultFingerprint(messages.getFileIdMesgs().first),
            rawData: rawData,
            dateTime: dateTime(start: start, activity: messages.getActivityMesgs().first),
            duration: duration,
            maxDepthMeters: maxDepth, averageDepthMeters: averageDepth, mode: mode,
            decoModel: decoModel(settings),
            location: startLocation(session: session) ?? samples.lazy.compactMap(\.location).first,
            salinity: salinity(settings),
            temperatures: temperatures == DiveTemperatures() ? nil : temperatures,
            gasMixes: gases.mixes, tanks: tanks.tanks, samples: samples,
            endLocation: endLocation(session: session) ?? samples.lazy.compactMap(\.location).last)
    }

    static func startingGas(_ mixes: [DiveGasMix], mode: DiveMode?) -> Int? {
        if mode == .closedCircuit || mode == .semiClosed, let diluent = mixes.firstIndex(where: { $0.usage == .diluent }) {
            return diluent
        }
        return mixes.count == 1 ? 0 : nil
    }

    private static func decoModel(_ settings: FITDiveSettingsMesg?) -> DecoModel? {
        // ZHL-16C is the only tissue model the FIT profile defines.
        guard let settings, settings.isModelValid(), settings.getModel() == FITTissueModelTypeZhl16c else { return nil }
        return DecoModel(algorithm: .buhlmann,
                         gradientFactorLow: settings.isGfLowValid() ? Int(settings.getGfLow()) : nil,
                         gradientFactorHigh: settings.isGfHighValid() ? Int(settings.getGfHigh()) : nil)
    }

    private static func salinity(_ settings: FITDiveSettingsMesg?) -> DiveSalinity? {
        guard let settings, settings.isWaterTypeValid() else { return nil }
        return DiveSalinity(water: settings.getWaterType() == FITWaterTypeFresh ? .fresh : .salt,
                            densityKilogramsPerCubicMeter: settings.isWaterDensityValid()
                                ? Double(settings.getWaterDensity()) : nil)
    }

    private static func startLocation(session: FITSessionMesg?) -> DiveLocation? {
        guard let session, session.isStartPositionLatValid(), session.isStartPositionLongValid() else { return nil }
        return DiveLocation(latitude: degrees(session.getStartPositionLat()),
                            longitude: degrees(session.getStartPositionLong()))
    }

    /// Where the diver surfaced: the fix the watch takes after the dive.
    private static func endLocation(session: FITSessionMesg?) -> DiveLocation? {
        guard let session, session.isEndPositionLatValid(), session.isEndPositionLongValid() else { return nil }
        return DiveLocation(latitude: degrees(session.getEndPositionLat()),
                            longitude: degrees(session.getEndPositionLong()))
    }

    private static func degrees(_ semicircles: FITSInt32) -> Double {
        Double(semicircles) * 180 / 2_147_483_648
    }

    private static func dateTime(start: FITDateTime, activity: FITActivityMesg?) -> DiveDateTime {
        // local_timestamp and timestamp describe the same instant; their
        // difference is the UTC offset. Without it only UTC is known.
        var offset = 0
        if let activity, activity.isTimestampValid(), activity.isLocalTimestampValid() {
            offset = Int(Int64(activity.getLocalTimestamp()) - Int64(activity.getTimestamp().timestamp))
        }
        let date = FITDate(timestamp: start).date
        return DiveDateTime(date: date, timeZone: TimeZone(secondsFromGMT: offset) ?? TimeZone(secondsFromGMT: 0)!)
    }

    private static func defaultFingerprint(_ fileID: FITFileIdMesg?) -> Data {
        guard let fileID, fileID.isTimeCreatedValid() else { return Data() }
        var bytes = withUnsafeBytes(of: fileID.getTimeCreated().timestamp.bigEndian) { Data($0) }
        if fileID.isSerialNumberValid() {
            bytes.append(contentsOf: withUnsafeBytes(of: fileID.getSerialNumber().bigEndian) { Data($0) })
        }
        return bytes
    }

    private static func diveMode(session: FITSessionMesg?) -> DiveMode? {
        guard let session, session.isSubSportValid() else { return nil }
        switch session.getSubSport() {
        case FITSubSportSingleGasDiving, FITSubSportMultiGasDiving: return .openCircuit
        case FITSubSportGaugeDiving: return .gauge
        case FITSubSportApneaDiving, FITSubSportApneaHunting: return .freedive
        case subSportCCRDiving: return .closedCircuit
        default: return nil
        }
    }
}

// Not named in the pinned FIT SDK.
private let subSportCCRDiving = FITSubSport(63)

private struct Timed<Value> {
    let time: FITDateTime
    let value: Value
}

private struct Gases {
    var mixes: [DiveGasMix] = []
    /// FIT gas message index to position in `mixes`.
    var position: [Int: Int] = [:]

    init(_ messages: [FITDiveGasMesg]) {
        var byIndex: [Int: DiveGasMix] = [:]
        for (order, message) in messages.enumerated() {
            guard message.isOxygenContentValid() else { continue }
            if message.isStatusValid(), message.getStatus() == FITDiveGasStatusDisabled { continue }
            let oxygen = Double(message.getOxygenContent()) / 100
            let helium = message.isHeliumContentValid() ? Double(message.getHeliumContent()) / 100 : 0
            let diluent = message.isModeValid() && message.getMode() == FITDiveGasModeClosedCircuitDiluent
            let index = message.isMessageIndexValid() ? Int(message.getMessageIndex()) : order
            byIndex[index] = DiveGasMix(oxygen: oxygen, helium: helium, usage: diluent ? .diluent : .none)
        }
        for (position, entry) in byIndex.sorted(by: { $0.key < $1.key }).enumerated() {
            mixes.append(entry.value)
            self.position[entry.key] = position
        }
    }
}

private struct Events {
    var gasSwitches: [Timed<Int>] = []
    /// True when switching to closed circuit, false on bailout to open circuit.
    var circuitSwitches: [Timed<Bool>] = []
    var setpoints: [Timed<Double>] = []

    init(_ messages: [FITEventMesg], low: Double?, high: Double?) {
        for message in messages {
            guard message.isTimestampValid(), message.isEventValid(), message.isDataValid() else { continue }
            let time = message.getTimestamp().timestamp, data = message.getData()
            if message.getEvent() == FITEventDiveGasSwitched {
                gasSwitches.append(.init(time: time, value: Int(data)))
                continue
            }
            guard message.getEvent() == FITEventDiveAlert else { continue }
            switch data {
            case FITUInt32(FITDiveAlertSwitchedToOpenCircuit): circuitSwitches.append(.init(time: time, value: false))
            case FITUInt32(FITDiveAlertSwitchedToClosedCircuit): circuitSwitches.append(.init(time: time, value: true))
            case FITUInt32(FITDiveAlertSetpointSwitchAutoLow), FITUInt32(FITDiveAlertSetpointSwitchManualLow):
                if let low { setpoints.append(.init(time: time, value: low)) }
            case FITUInt32(FITDiveAlertSetpointSwitchAutoHigh), FITUInt32(FITDiveAlertSetpointSwitchManualHigh):
                if let high { setpoints.append(.init(time: time, value: high)) }
            default: break
            }
        }
        gasSwitches.sort { $0.time < $1.time }
        circuitSwitches.sort { $0.time < $1.time }
        setpoints.sort { $0.time < $1.time }
    }
}

private struct Tanks {
    var tanks: [DiveTank] = []
    /// Pressure readings per entry of `tanks`, oldest first.
    var updates: [[Timed<Double>]] = []

    init(updates updateMessages: [FITTankUpdateMesg], summaries: [FITTankSummaryMesg]) {
        var order: [FITAntChannelId] = []
        var readings: [FITAntChannelId: [Timed<Double>]] = [:]
        var summary: [FITAntChannelId: (begin: Double?, end: Double?)] = [:]
        for message in updateMessages where message.isSensorValid() && message.isTimestampValid() && message.isPressureValid() {
            let sensor = message.getSensor()
            if readings[sensor] == nil, summary[sensor] == nil { order.append(sensor) }
            readings[sensor, default: []].append(.init(time: message.getTimestamp().timestamp, value: Double(message.getPressure())))
        }
        for message in summaries where message.isSensorValid() {
            let sensor = message.getSensor()
            if readings[sensor] == nil, summary[sensor] == nil { order.append(sensor) }
            summary[sensor] = (message.isStartPressureValid() ? Double(message.getStartPressure()) : nil,
                               message.isEndPressureValid() ? Double(message.getEndPressure()) : nil)
        }
        for sensor in order {
            let series = (readings[sensor] ?? []).sorted { $0.time < $1.time }
            guard let begin = summary[sensor]?.begin ?? series.first?.value,
                  let end = summary[sensor]?.end ?? series.last?.value else { continue }
            // A paired transmitter that was not in use reports 0 bar and no readings.
            if series.isEmpty, begin == 0, end == 0 { continue }
            tanks.append(DiveTank(beginPressureBar: begin, endPressureBar: end))
            updates.append(series)
        }
    }
}
#endif
