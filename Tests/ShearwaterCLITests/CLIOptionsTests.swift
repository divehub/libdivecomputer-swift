import XCTest
@testable import ShearwaterCLI

final class CLIOptionsTests: XCTestCase {
    func testDummyDefaultsAndFingerprint() throws {
        let options = try CLIOptions.parse(["download", "--dummy", "--fingerprint", "0x0102AABB", "--limit", "1"])
        XCTAssertEqual(options.product, "Teric")
        XCTAssertEqual(options.fingerprint, Data([1, 2, 0xAA, 0xBB]))
        XCTAssertEqual(options.limit, 1)
    }

    func testRealDownloadResolvesProductAfterDiscovery() throws {
        XCTAssertNil(try CLIOptions.parse(["download"]).product)
    }

    func testSyncTimeAcceptsConnectionOptionsOnly() throws {
        let options = try CLIOptions.parse(["sync-time", "--dummy"])
        XCTAssertEqual(options.command, .syncTime)
        XCTAssertEqual(options.product, "Teric")
        XCTAssertNil(try CLIOptions.parse(["sync-time", "--timeout", "5"]).product)
    }

    func testInvalidArgumentsFailBeforeBluetooth() {
        let cases = [
            ["decode"], ["download", "--product"], ["scan", "--product", "Teric"],
            ["scan", "--timeout", "nan"], ["scan", "--timeout", "0"], ["scan", "--timeout", "-1"],
            ["download", "--dummy", "--limit", "0"], ["download", "--dummy", "--fingerprint", "ABC"],
            ["download", "--dummy", "--fingerprint", "GG"], ["download", "--dummy", "--device", "wrong"],
            ["download", "--dummy", "--product", "Perdix"], ["decode", "--product", "Teric"],
            ["scan", "--dummy", "--dummy"], ["download", "--dummy", "--typo"],
            ["sync-time", "--limit", "1"], ["sync-time", "--fingerprint", "AA"], ["sync-time", "--output", "x"],
        ]
        for arguments in cases { XCTAssertThrowsError(try CLIOptions.parse(arguments), "\(arguments)") }
    }
}
