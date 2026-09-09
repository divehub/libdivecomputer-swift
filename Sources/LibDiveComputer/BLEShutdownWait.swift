import Foundation

/// CoreBluetooth has no delivery acknowledgement for writes without response.
/// Keep the link alive for a bounded interval after the final write; this is a
/// best-effort settling period, not proof of a remote protocol acknowledgement.
final class BLEShutdownWait: @unchecked Sendable {
    private let condition = NSCondition()
    private var lastWrite: UInt64?
    private var cancelled = false

    func recordWrite() {
        condition.lock()
        if !cancelled { lastWrite = DispatchTime.now().uptimeNanoseconds }
        condition.broadcast()
        condition.unlock()
    }

    /// Invoke only on the C worker, never on the Bluetooth callback queue.
    func wait(milliseconds: Int) -> BLEStreamOperationStatus {
        guard milliseconds >= 0, milliseconds <= 60_000 else { return .invalidArguments }
        condition.lock()
        defer { condition.unlock() }
        while !cancelled {
            guard let lastWrite else { return .success }
            let elapsed = DispatchTime.now().uptimeNanoseconds - lastWrite
            let interval = UInt64(milliseconds) * 1_000_000
            guard elapsed < interval else { return .success }
            let remaining = TimeInterval(interval - elapsed) / 1_000_000_000
            _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
        }
        return .noDevice
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }
}
