import ObjcFIT
import SwiftFIT
import XCTest
@testable import LibDiveComputer

final class GarminFITParserTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "fit", subdirectory: "Garmin"))
    }

    func testClosedCircuitDiveWithBailoutAndTransmitter() throws {
        let log = try GarminFITParser.parse(fileURL: fixture("20790151505"))
        XCTAssertEqual(log.mode, .closedCircuit)
        XCTAssertEqual(log.dateTime, DiveDateTime(year: 2025, month: 10, day: 25, hour: 15, minute: 11, second: 17,
                                                  timezoneOffsetSeconds: 32_400))
        XCTAssertEqual(try XCTUnwrap(log.duration), 3555, accuracy: 1)
        XCTAssertEqual(log.source, .garminFIT)
        XCTAssertEqual(log.maxDepthMeters ?? 0, 26.018, accuracy: 0.001)
        XCTAssertEqual(log.samples.count, 2667)
        XCTAssertEqual(log.fingerprint.count, 8)
        XCTAssertEqual(log.rawData, try Data(contentsOf: fixture("20790151505")))

        XCTAssertEqual(log.gasMixes.map(\.usage), [.diluent, .none, .none]) // diluent, then two open-circuit gases
        XCTAssertEqual(Set(log.samples.compactMap(\.gasMixIndex)), [0, 1, 2])
        // Low and high setpoints on the loop; none after bailing out to open circuit.
        let setpoints = log.samples.map { $0.setpoint.map { ($0 * 10).rounded() / 10 } }
        XCTAssertTrue(setpoints.contains(0.7))
        XCTAssertTrue(setpoints.contains(1.3))
        XCTAssertTrue(setpoints.contains(nil))
        // The bailout shows as the circuit in use per sample.
        XCTAssertEqual(Set(log.samples.compactMap(\.mode)), [.closedCircuit, .openCircuit])
        XCTAssertTrue(log.samples.filter { $0.mode == .openCircuit }.allSatisfy { $0.setpoint == nil })
        XCTAssertFalse(log.samples.allSatisfy(\.ppo2.isEmpty))

        // Only the transmitter in use becomes a tank; its readings land on samples.
        XCTAssertEqual(log.tanks.count, 1)
        XCTAssertEqual(try XCTUnwrap(log.tanks[0].beginPressureBar), 176.02, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(log.tanks[0].endPressureBar), 139.79, accuracy: 0.01)
        XCTAssertEqual(log.samples.reduce(0) { $0 + $1.pressures.count }, 788)
        XCTAssertTrue(log.samples.flatMap(\.pressures).allSatisfy { $0.tankIndex == 0 })
    }

    func testSampleUnitsFollowCParserConventions() throws {
        let log = try GarminFITParser.parse(fileURL: fixture("20798077560"))
        XCTAssertEqual(log.samples.first?.time, 0)
        XCTAssertTrue(log.samples.map(\.time) == log.samples.map(\.time).sorted())
        XCTAssertLessThanOrEqual(log.samples.compactMap(\.cns).max() ?? 1, 1) // fraction, not percent
        let deco = try XCTUnwrap(log.samples.compactMap(\.deco).first { $0.kind == .decoStop })
        XCTAssertGreaterThan(deco.depthMeters ?? 0, 0)
        XCTAssertNotNil(deco.time)
        let ndl = try XCTUnwrap(log.samples.compactMap(\.deco).first { $0.kind == .noDecompression })
        XCTAssertEqual(ndl.depthMeters, 0)
        XCTAssertEqual(log.decoModel?.algorithm, .buhlmann)
        XCTAssertNotNil(log.decoModel?.gradientFactorLow)
        XCTAssertNotNil(log.salinity)
    }

    func testOpenCircuitDiveFromDataInAnotherTimeZone() throws {
        let data = try Data(contentsOf: fixture("21019905244"))
        let log = try GarminFITParser.parse(data: data, fingerprint: Data([1, 2]))
        XCTAssertEqual(log.mode, .openCircuit)
        XCTAssertEqual(log.dateTime?.timezoneOffsetSeconds, 25_200)
        XCTAssertEqual(log.gasMixes.count, 1)
        XCTAssertEqual(log.gasMixes.first?.oxygen, 0.21)
        XCTAssertTrue(log.tanks.isEmpty)
        XCTAssertTrue(log.samples.allSatisfy { $0.setpoint == nil })
        XCTAssertEqual(log.fingerprint, Data([1, 2]))
    }

    func testEntryAndSurfacingPositionsComeFromTheSession() throws {
        let log = try GarminFITParser.parse(fileURL: fixture("20798077560"))
        let entry = try XCTUnwrap(log.location), exit = try XCTUnwrap(log.endLocation)
        XCTAssertEqual(entry.latitude, 35.02907, accuracy: 0.0001)
        XCTAssertEqual(entry.longitude, 138.78915, accuracy: 0.0001)
        // The watch fixes the position again on surfacing, a little way from the entry.
        XCTAssertNotEqual(exit, entry)
        XCTAssertEqual(exit.latitude, entry.latitude, accuracy: 0.01)
        XCTAssertEqual(exit.longitude, entry.longitude, accuracy: 0.01)
        // A dive with no fix on surfacing has no end position.
        XCTAssertNil(try GarminFITParser.parse(fileURL: fixture("21019905244")).endLocation)
    }

    func testDefaultFingerprintIsStablePerActivity() throws {
        let first = try GarminFITParser.parse(fileURL: fixture("20790151505")).fingerprint
        XCTAssertEqual(first, try GarminFITParser.parse(data: Data(contentsOf: fixture("20790151505"))).fingerprint)
        XCTAssertNotEqual(first, try GarminFITParser.parse(fileURL: fixture("20798077560")).fingerprint)
    }

    func testReparseFromStoredSourceMatches() throws {
        let log = try GarminFITParser.parse(fileURL: fixture("20798077560"))
        XCTAssertEqual(try DiveLog.decode(rawData: log.rawData, source: log.source, fingerprint: log.fingerprint), log)
        XCTAssertEqual(log.source.fileExtension, "fit")
    }

    func testLaterGasSwitchDoesNotApplyBeforeItsTimestamp() throws {
        // Open circuit, two gases, a switch to the second at 60 s only.
        let late = try GarminFITParser.parse(messages: syntheticDive(switches: [(60, 1)]), rawData: Data(), fingerprint: nil)
        XCTAssertEqual(late.samples.filter { $0.time < 60 }.map(\.gasMixIndex), Array(repeating: nil, count: 6))
        XCTAssertEqual(Set(late.samples.filter { $0.time >= 60 }.map(\.gasMixIndex)), [1])
        // A switch logged at the first sample sets the starting gas.
        let logged = try GarminFITParser.parse(messages: syntheticDive(switches: [(0, 0), (60, 1)]), rawData: Data(), fingerprint: nil)
        XCTAssertEqual(logged.samples.map(\.gasMixIndex), (0..<12).map { $0 < 6 ? 0 : 1 })
    }

    /// Records every 10 s for 2 minutes from FIT time 1_000_000, gases 21% and 50%.
    private func syntheticDive(switches: [(seconds: UInt32, gas: UInt32)]) -> FITMessages {
        let listener = FITListener()
        let start: FITDateTime = 1_000_000
        let session = FITSessionMesg()
        session.setStartTime(FITDate(timestamp: start))
        session.setSport(FITSportDiving)
        session.setSubSport(FITSubSportMultiGasDiving)
        listener.onMesg(session)
        for (index, oxygen) in [21, 50].enumerated() {
            let gas = FITDiveGasMesg()
            gas.setMessageIndex(FITMessageIndex(index))
            gas.setOxygenContent(FITUInt8(oxygen))
            gas.setStatus(FITDiveGasStatusEnabled)
            gas.setMode(FITDiveGasModeOpenCircuit)
            listener.onMesg(gas)
        }
        for second in stride(from: UInt32(0), to: 120, by: 10) {
            let record = FITRecordMesg()
            record.setTimestamp(FITDate(timestamp: start + second))
            record.setDepth(10)
            listener.onMesg(record)
        }
        for change in switches {
            let event = FITEventMesg()
            event.setTimestamp(FITDate(timestamp: start + change.seconds))
            event.setEvent(FITEventDiveGasSwitched)
            event.setEventType(FITEventTypeMarker)
            event.setData(change.gas)
            listener.onMesg(event)
        }
        return listener.messages
    }

    func testStartingGasIsUnknownWithoutAStartSwitchUnlessUnambiguous() {
        let air = DiveGasMix(oxygen: 0.21), deco = DiveGasMix(oxygen: 0.5)
        let diluent = DiveGasMix(oxygen: 0.21, usage: .diluent)
        XCTAssertNil(GarminFITParser.startingGas([air, deco], mode: .openCircuit))
        XCTAssertEqual(GarminFITParser.startingGas([air], mode: .openCircuit), 0)
        XCTAssertEqual(GarminFITParser.startingGas([air, diluent], mode: .closedCircuit), 1)
        XCTAssertNil(GarminFITParser.startingGas([], mode: nil))
    }

    func testNonFITDataIsRejected() {
        XCTAssertThrowsError(try GarminFITParser.parse(data: Data(repeating: 0, count: 64)))
    }

    func testParsedLogRoundTripsThroughJSON() throws {
        let log = try GarminFITParser.parse(fileURL: fixture("21019905244"))
        XCTAssertEqual(try JSONDecoder().decode(DiveLog.self, from: JSONEncoder().encode(log)), log)
    }
}
