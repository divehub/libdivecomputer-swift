import XCTest
@testable import LibDiveComputer

final class DiveComputerTests: XCTestCase {
    func testCParserPreservesTericSummaryTanksSamplesAndBytes() throws {
        let fixture = try DummyDiveFixture.bundledTeric()
        let descriptor = try DiveComputerDescriptor.shearwater(product: "teric")
        XCTAssertEqual(descriptor.model, 8)
        XCTAssertTrue(descriptor.supportsBLE)
        let dive = try DiveLogParser.parse(data: fixture.rawData, descriptor: descriptor, fingerprint: fixture.fingerprint)
        XCTAssertEqual(dive.rawData, fixture.rawData)
        XCTAssertEqual(dive.fingerprint, fixture.fingerprint)
        XCTAssertEqual(dive.duration, 5449)
        XCTAssertEqual(dive.source, .libdivecomputer(descriptor))
        XCTAssertEqual(dive.mode, .openCircuit)
        XCTAssertEqual(try XCTUnwrap(dive.maxDepthMeters), 15.8, accuracy: 0.001)
        XCTAssertEqual(dive.dateTime?.timezoneOffsetSeconds, 32400)
        XCTAssertEqual(dive.dateTime?.hour, 11)
        XCTAssertEqual(dive.samples.count, 557)
        XCTAssertEqual(dive.samples.flatMap(\.pressures).count, 1112)
        XCTAssertEqual(dive.tanks.count, 2)
        XCTAssertEqual(dive.gasMixes.count, 1)
        XCTAssertEqual(try XCTUnwrap(dive.tanks[0].beginPressureBar), 223.94, accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(dive.tanks[1].endPressureBar), 66.05, accuracy: 0.02)
        XCTAssertEqual(dive.tanks.map(\.usage), [.sidemount, .sidemount])
        XCTAssertEqual(dive.decoModel, DecoModel(algorithm: .buhlmann, conservatism: 0,
                                                 gradientFactorLow: 40, gradientFactorHigh: 85))
        XCTAssertEqual(dive.salinity, DiveSalinity(water: .salt, densityKilogramsPerCubicMeter: 1020))
        XCTAssertEqual(try XCTUnwrap(dive.atmosphericPressureBar), 1.014, accuracy: 0.001)
        XCTAssertEqual(Set(dive.samples.compactMap(\.deco?.kind)), [.noDecompression])
        XCTAssertEqual(dive.samples.compactMap(\.remainingBottomTime).count, 543)
        XCTAssertEqual(try DiveLog.decode(rawData: dive.rawData, source: dive.source, fingerprint: dive.fingerprint), dive)
        XCTAssertEqual(Set(dive.samples.flatMap(\.pressures).map(\.tankIndex)), [0, 1])
        XCTAssertEqual(try JSONDecoder().decode(DiveLog.self, from: JSONEncoder().encode(dive)), dive)
    }

    func testEnumsDecodeEarlierIntegerEncoding() throws {
        // Apps persisted tanks and deco types before these became Swift enums.
        let tank = try JSONDecoder().decode(DiveTank.self, from: Data(
            #"{"gasMixIndex":0,"beginPressureBar":200,"endPressureBar":50,"usage":3}"#.utf8))
        XCTAssertEqual(tank, DiveTank(gasMixIndex: 0, beginPressureBar: 200, endPressureBar: 50, usage: .sidemount))
        XCTAssertEqual(try JSONDecoder().decode([DecoKind].self, from: Data("[0,2,\"deepStop\"]".utf8)),
                       [.noDecompression, .decoStop, .deepStop])
        XCTAssertThrowsError(try JSONDecoder().decode(GasUsage.self, from: Data("9".utf8)))
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(GasUsage.diluent), as: UTF8.self), #""diluent""#)
    }

    func testMalformedLogAndFingerprintAreRejected() throws {
        let descriptor = try DiveComputerDescriptor.shearwater(product: "Teric")
        XCTAssertThrowsError(try DiveLogParser.parse(data: Data(), descriptor: descriptor))
        XCTAssertThrowsError(try DiveLogParser.parse(data: Data(repeating: 0, count: 80), descriptor: descriptor))
        for text in ["", "0x", "abc", "GG", "０１"] { XCTAssertThrowsError(try Data(hexString: text)) }
        XCTAssertEqual(try Data(hexString: "0x01abCD").hexString, "01ABCD")
    }

    func testDummyOrderingLimitFingerprintAndProgress() async throws {
        let raw = try DummyDiveFixture.bundledTeric().rawData
        let fixtures = (1...3).map { DummyDiveFixture(rawData: raw, fingerprint: Data([0, 0, 0, UInt8($0)])) }
        let device = try DummyDiveComputer(fixtures: fixtures, delayMilliseconds: 0)
        let progress = ProgressRecorder()
        let first = try await device.download(options: .init(limit: 2), progress: { progress.record($0) })
        XCTAssertEqual(first.dives.first?.mode, .openCircuit)
        XCTAssertEqual(first.dives.map(\.fingerprint), fixtures.prefix(2).map(\.fingerprint))
        XCTAssertEqual(first.latestFingerprint, fixtures[0].fingerprint)
        XCTAssertEqual(progress.values.last?.downloadedDives, 2)
        let incremental = try await device.download(options: .init(fingerprint: fixtures[1].fingerprint))
        XCTAssertEqual(incremental.dives.map(\.fingerprint), [fixtures[0].fingerprint])
        let unchanged = try await device.download(options: .init(fingerprint: fixtures[0].fingerprint))
        XCTAssertTrue(unchanged.dives.isEmpty)
        let unknown = try await device.download(options: .init(fingerprint: Data([9])))
        XCTAssertEqual(unknown.dives.count, 3)
        await device.close()
        do { _ = try await device.download(); XCTFail("Closed device downloaded") } catch {}
    }

    func testDummyFailureCancellationAndCloseDuringDownload() async throws {
        let failing = try DummyDiveComputer(delayMilliseconds: 0, failureAfterDives: 0)
        do { _ = try await failing.download(); XCTFail("Expected simulated failure") } catch {}
        await failing.close()
        let device = try DummyDiveComputer(delayMilliseconds: 10_000)
        let started = expectation(description: "Started")
        let task = Task {
            try await device.download(options: .init(), progress: { _ in started.fulfill() })
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        await device.close()

        let closing = try DummyDiveComputer(delayMilliseconds: 50)
        let startedClosing = expectation(description: "Started before close")
        let pending = Task { try await closing.download(options: .init(), progress: { _ in startedClosing.fulfill() }) }
        await fulfillment(of: [startedClosing], timeout: 2)
        await closing.close()
        do { _ = try await pending.value; XCTFail("Close should interrupt download") } catch {}
    }

    @MainActor
    func testDummyTransportUsesSameAppInterface() async throws {
        let configuration = DummyDiveComputerConfiguration()
        let discovery = try configuration.discovery()
        XCTAssertTrue(discovery.isDummy)
        let device = DummyDiveComputerSession()
        try await device.attach(configuration: configuration)
        let result = try await device.download()
        XCTAssertEqual(result.dives.count, 1)
        await device.close()
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DiveDownloadProgress] = []
    var values: [DiveDownloadProgress] { lock.lock(); defer { lock.unlock() }; return storage }
    func record(_ value: DiveDownloadProgress) { lock.lock(); storage.append(value); lock.unlock() }
}
