import Clibdivecomputer
import XCTest

final class ClibdivecomputerImportTests: XCTestCase {
    func testContextLifecycleAndBLETransportAreImportableFromSwift() {
        var context: OpaquePointer?

        XCTAssertEqual(dc_context_new(&context), DC_STATUS_SUCCESS)
        XCTAssertNotNil(context)
        XCTAssertEqual(DC_TRANSPORT_BLE.rawValue, 1 << 5)

        XCTAssertEqual(dc_context_free(context), DC_STATUS_SUCCESS)
    }
}
