import XCTest

@testable import LibDiveComputer

final class DiscoveryAndSessionTests: XCTestCase {
    private func identify(_ name: String?, _ services: [String]) throws -> DiveComputerIdentification {
        try DiveComputerDiscoveryRules.identify(
            advertisement: .init(id: UUID(), localName: name, rssi: -55, serviceUUIDs: services))
    }

    func testServiceNormalizationAndExcludedServices() throws {
        XCTAssertEqual(
            DiveComputerDiscoveryRules.normalizeUUID("fcef"), "0000FCEF-0000-1000-8000-00805F9B34FB")
        XCTAssertEqual(
            DiveComputerDiscoveryRules.normalizeUUID("0000fcef"),
            DiveComputerDiscoveryRules.normalizeUUID("FCEF"))
        XCTAssertNil(DiveComputerDiscoveryRules.normalizeUUID("nope"))
        for service in DiveComputerDiscoveryRules.excludedServiceUUIDStrings {
            XCTAssertEqual(try identify("Teric", [service]).state, .unrecognized)
            XCTAssertFalse(DiveComputerDiscoveryRules.serviceUUIDStrings.contains(service))
        }
    }

    func testDNAAndFreedomSharedServiceCannotSelectWrongDriver() throws {
        XCTAssertEqual(try identify("DNA", ["FCEF"]).state, .unrecognized)
        XCTAssertEqual(try identify(nil, ["FCEF"]).state, .ambiguous)
        let freedom = try identify("Freedom 12345", ["FCEF"])
        XCTAssertEqual(freedom.profileIDs, ["divesoft"])
        XCTAssertEqual(freedom.state, .unsupported)
        XCTAssertFalse(freedom.candidates.isEmpty)
        XCTAssertThrowsError(try freedom.resolve())
        XCTAssertEqual(
            try identify("Freedom", ["FCEF", "0BCB0001-0BE0-4C5A-8F2B-CCB9E8CDBB1F"]).state, .unrecognized)
    }

    func testSharedUARTAndConflictingProfilesStayAmbiguous() throws {
        let uart = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
        XCTAssertEqual(try identify("Keyboard", [uart]).state, .ambiguous)
        XCTAssertEqual(
            try identify(nil, [uart, "6E400001-B5A3-F393-E0A9-E50E24DC10B8"]).profileIDs, ["cressi"])
        XCTAssertEqual(try identify(nil, ["FCEF", ShearwaterBLE.serviceUUID.uuidString]).state, .ambiguous)
    }

    func testShearwaterAutomaticOpeningKeepsModelAmbiguityAndOverrides() throws {
        let result = try identify("Petrel", [ShearwaterBLE.serviceUUID.uuidString])
        XCTAssertEqual(result.state, .supported)
        XCTAssertGreaterThan(result.candidates.count, 1)
        XCTAssertEqual(try result.resolve().product, "Petrel 2")
        XCTAssertEqual(
            try result.resolve(descriptorOverride: .shearwater(product: "Petrel 2")).product, "Petrel 2")
        XCTAssertThrowsError(try result.resolve(descriptorOverride: .shearwater(product: "Predator")))
        XCTAssertEqual(
            try identify(nil, [ShearwaterBLE.serviceUUID.uuidString]).resolve().product, "Petrel 2")
        let perdix3 = try DiveComputerDescriptor.shearwater(product: "Perdix 3")
        XCTAssertFalse(result.candidates.contains(perdix3))
        XCTAssertThrowsError(try result.resolve(descriptorOverride: perdix3))
        let v2 = try identify("Perdix 3", ["1AA44039-1667-4B29-87CC-DFECAAF31D97"])
        XCTAssertEqual(v2.state, .unsupported)
        XCTAssertEqual(v2.candidates, [perdix3])
        XCTAssertThrowsError(try v2.resolve(descriptorOverride: perdix3))
    }

    func testExplicitOverrideForRenamedShearwaterCannotOverrideSharedServiceAmbiguity() throws {
        let renamed = try identify("My computer", [ShearwaterBLE.serviceUUID.uuidString])
        XCTAssertEqual(renamed.state, .ambiguous)
        XCTAssertThrowsError(try renamed.resolve())
        XCTAssertEqual(try renamed.resolve(descriptorOverride: .shearwater(product: "Teric")).product, "Teric")
        let shared = try identify(nil, ["FCEF"])
        XCTAssertThrowsError(try shared.resolve(descriptorOverride: .shearwater(product: "Teric")))
    }

    @MainActor
    func testDummyMulticastStateDownloadAndResume() async throws {
        let session = DummyDiveComputerSession()
        var first = session.events.makeAsyncIterator()
        var second = session.events.makeAsyncIterator()
        let a = await first.next()
        let b = await second.next()
        XCTAssertEqual(a, .detached)
        XCTAssertEqual(b, .detached)
        try await session.attach(
            configuration: .init(connectionDelayMilliseconds: 0, downloadDelayMilliseconds: 0))
        let preparing = await first.next()
        let ready = await first.next()
        XCTAssertEqual(preparing, .preparing)
        XCTAssertEqual(ready, .ready)
        let otherPreparing = await second.next()
        let otherReady = await second.next()
        XCTAssertEqual(otherPreparing, .preparing)
        XCTAssertEqual(otherReady, .ready)
        let result = try await session.download()
        XCTAssertEqual(result.dives.count, 1)
        let resumed = try await session.download(
            options: .init(fingerprint: try XCTUnwrap(result.latestFingerprint)))
        XCTAssertTrue(resumed.dives.isEmpty)
        session.detach()
        XCTAssertEqual(session.state, .detached)
        await session.close()
    }

    @MainActor
    func testDisconnectDuringSetupCannotAttachLateAndCanStartFresh() async throws {
        let session = DummyDiveComputerSession()
        let pending = Task {
            try await session.attach(configuration: .init(connectionDelayMilliseconds: 30_000))
        }
        for _ in 0..<100 where session.state != .preparing { await Task.yield() }
        XCTAssertEqual(session.state, .preparing)
        session.detach()
        try await session.attach(configuration: .init(connectionDelayMilliseconds: 0))
        do {
            try await pending.value
            XCTFail("Old attachment succeeded")
        } catch {}
        XCTAssertEqual(session.state, .ready)
        await session.close()
    }

    @MainActor
    func testSetupFailureAndCancellationAreObservable() async throws {
        let session = DummyDiveComputerSession()
        let error = DiveComputerError(.setupTimeout, "Simulated notification timeout")
        do {
            try await session.attach(configuration: .init(connectionDelayMilliseconds: 0, setupError: error))
            XCTFail("Setup succeeded")
        } catch {}
        XCTAssertEqual(session.state, .failed(error))
        let pending = Task {
            try await session.attach(configuration: .init(connectionDelayMilliseconds: 30_000))
        }
        for _ in 0..<100 where session.state != .preparing { await Task.yield() }
        pending.cancel()
        do {
            try await pending.value
            XCTFail("Cancelled setup succeeded")
        } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(session.state, .detached)
    }

    @MainActor
    func testDisconnectionDuringDownloadRejectsConcurrentOperations() async throws {
        let session = DummyDiveComputerSession()
        try await session.attach(
            configuration: .init(connectionDelayMilliseconds: 0, downloadDelayMilliseconds: 50))
        let pending = Task { try await session.download() }
        for _ in 0..<100 where session.state != .downloading { await Task.yield() }
        do {
            _ = try await session.download()
            XCTFail("Concurrent download succeeded")
        } catch {}
        session.linkDidDisconnect()
        do {
            _ = try await pending.value
            XCTFail("Disconnected download succeeded")
        } catch {}
        guard case .failed(let error) = session.state else { return XCTFail("Missing failure") }
        XCTAssertEqual(error.code, .disconnected)
        await session.close()
    }
}

@MainActor
private final class ShutdownRecorder {
    var events: [String] = []
    var duringClose: (() -> Void)?
    func closed() { events.append("close"); duringClose?() }
}

private actor ShutdownDevice: DiveComputerDevice {
    nonisolated let descriptor: DiveComputerDescriptor
    let recorder: ShutdownRecorder
    init(recorder: ShutdownRecorder) throws {
        self.recorder = recorder
        descriptor = try .shearwater(product: "Teric")
    }
    func download(options: DiveDownloadOptions, progress: (@Sendable (DiveDownloadProgress) -> Void)?)
        async throws -> DiveDownload
    {
        .init(descriptor: descriptor, dives: [])
    }
    func close() async { await recorder.closed() }
}

extension DiscoveryAndSessionTests {
    @MainActor
    func testDeviceDisconnectDuringOrderlyCloseIsNotAProtocolFailure() async throws {
        let recorder = ShutdownRecorder()
        let device = try ShutdownDevice(recorder: recorder)
        let lifecycle = DiveSessionLifecycle()
        recorder.duringClose = { lifecycle.disconnected() }
        try await lifecycle.attach(abort: { recorder.events.append("abort") }) { device }
        await lifecycle.close()
        XCTAssertEqual(lifecycle.state, .detached)
        XCTAssertEqual(recorder.events, ["close", "abort"])
    }

    @MainActor
    func testOrderlyCloseFinishesDriverBeforeAbortingStream() async throws {
        let recorder = ShutdownRecorder()
        let device = try ShutdownDevice(recorder: recorder)
        let lifecycle = DiveSessionLifecycle()
        try await lifecycle.attach(abort: { recorder.events.append("abort") }) { device }
        await lifecycle.close()
        await lifecycle.close()
        XCTAssertEqual(recorder.events, ["close", "abort"])
    }

    @MainActor
    func testDetachWakesStreamBeforeWaitingForDriverClose() async throws {
        let recorder = ShutdownRecorder()
        let device = try ShutdownDevice(recorder: recorder)
        let lifecycle = DiveSessionLifecycle()
        try await lifecycle.attach(abort: { recorder.events.append("abort") }) { device }
        lifecycle.detach()
        XCTAssertEqual(recorder.events.first, "abort")
        await lifecycle.close()
        XCTAssertEqual(recorder.events, ["abort", "close"])
    }

    @MainActor
    func testDummyTimeSyncReturnsToReadyAndUnsupportedKeepsSession() async throws {
        let session = DummyDiveComputerSession()
        try await session.attach(configuration: .init(connectionDelayMilliseconds: 0, downloadDelayMilliseconds: 0))
        var states = session.events.makeAsyncIterator()
        _ = await states.next()
        try await session.syncTime()
        let syncing = await states.next()
        let ready = await states.next()
        XCTAssertEqual(syncing, .syncingTime)
        XCTAssertEqual(ready, .ready)

        let rejecting = DummyDiveComputerSession()
        try await rejecting.attach(configuration: .init(
            connectionDelayMilliseconds: 0, downloadDelayMilliseconds: 0, supportsTimeSync: false))
        do { try await rejecting.syncTime(); XCTFail("Unsupported sync accepted") } catch let error as DiveComputerError {
            XCTAssertEqual(error.code, .unsupported)
        }
        XCTAssertEqual(rejecting.state, .ready)
        let afterRejection = try await rejecting.download()
        XCTAssertEqual(afterRejection.dives.count, 1)
    }

    func testDummyRecordsWallClockInRequestedZone() async throws {
        let device = try DummyDiveComputer(delayMilliseconds: 0)
        try await device.syncTime(to: Date(timeIntervalSince1970: 1_796_819_696), timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        let written = await device.syncedTimes
        XCTAssertEqual(written, [DiveDateTime(year: 2026, month: 12, day: 9, hour: 21, minute: 34, second: 56, timezoneOffsetSeconds: 32_400)])
    }
}
