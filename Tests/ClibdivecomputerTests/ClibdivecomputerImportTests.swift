import Clibdivecomputer
import XCTest

final class ClibdivecomputerImportTests: XCTestCase {
    func testVersionHeaderAndLinkedLibraryAgree() {
        var version = dc_version_t()
        let text = String(cString: dc_version(&version))
        XCTAssertEqual(text, DC_VERSION)
        XCTAssertEqual(version.major, UInt32(DC_VERSION_MAJOR))
        XCTAssertEqual(version.minor, UInt32(DC_VERSION_MINOR))
        XCTAssertEqual(version.micro, UInt32(DC_VERSION_MICRO))
        XCTAssertNotEqual(dc_version_check(version.major, version.minor, version.micro), 0)
    }

    func testContextLifecycleAndBLETransportAreImportableFromSwift() {
        var context: OpaquePointer?

        XCTAssertEqual(dc_context_new(&context), DC_STATUS_SUCCESS)
        XCTAssertNotNil(context)
        XCTAssertEqual(DC_TRANSPORT_BLE.rawValue, 1 << 5)

        XCTAssertEqual(dc_context_free(context), DC_STATUS_SUCCESS)
    }
}
