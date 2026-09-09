import XCTest
@testable import LibDiveComputer

final class BLEShutdownWaitTests: XCTestCase {
    func testNoPendingWriteNeedsNoShutdownWait() {
        XCTAssertEqual(BLEShutdownWait().wait(milliseconds: 500), .success)
    }

    func testFinalWriteGetsItsSettlingInterval() async {
        let wait = BLEShutdownWait()
        let start = DispatchTime.now().uptimeNanoseconds
        wait.recordWrite()
        let result = await finish(wait, milliseconds: 30)
        XCTAssertEqual(result, .success)
        XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - start, 30_000_000)
    }

    func testDisconnectInterruptsShutdownWait() async {
        let wait = BLEShutdownWait()
        wait.recordWrite()
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { wait.cancel() }
        let result = await finish(wait, milliseconds: 5_000)
        XCTAssertEqual(result, .noDevice)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        wait.recordWrite()
        XCTAssertEqual(wait.wait(milliseconds: 500), .noDevice)
    }

    private func finish(_ wait: BLEShutdownWait, milliseconds: Int) async -> BLEStreamOperationStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: wait.wait(milliseconds: milliseconds))
            }
        }
    }
}
