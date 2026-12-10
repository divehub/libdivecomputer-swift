import Foundation

#if canImport(CoreBluetooth)
    @preconcurrency import CoreBluetooth
#endif

public enum DiveComputerSessionState: Sendable, Equatable {
    case detached, preparing, ready, downloading, syncingTime
    case failed(DiveComputerError)
}

/// Shared real/dummy protocol operations. The host owns physical scan/link state.
@MainActor
public protocol DiveComputerSessionProviding: AnyObject {
    var state: DiveComputerSessionState { get }
    var events: AsyncStream<DiveComputerSessionState> { get }
    func download(options: DiveDownloadOptions, progress: (@Sendable (DiveDownloadProgress) -> Void)?)
        async throws -> DiveDownload
    /// Sets the device clock while the session is ready. Unsupported devices throw
    /// `.unsupported` and stay ready; other failures end the session.
    func syncTime(to date: Date, timeZone: TimeZone) async throws
    func detach()
    func close() async
}

extension DiveComputerSessionProviding {
    public func download(options: DiveDownloadOptions = .init()) async throws -> DiveDownload {
        try await download(options: options, progress: nil)
    }

    /// Hosts that predate time sync keep compiling; their sessions report it as unsupported.
    public func syncTime(to date: Date, timeZone: TimeZone) async throws {
        throw DiveComputerError(.unsupported, "This session does not support setting the device clock")
    }

    /// Sets the device clock to now in the host's current time zone.
    public func syncTime() async throws {
        try await syncTime(to: Date(), timeZone: .current)
    }
}

/// One lifecycle implementation for physical and simulated protocol sessions.
@MainActor
final class DiveSessionLifecycle {
    private(set) var state: DiveComputerSessionState = .detached
    private var observers: [UUID: AsyncStream<DiveComputerSessionState>.Continuation] = [:]
    private var generation = UUID()
    private var device: (any DiveComputerDevice)?
    private var abort: (() -> Void)?
    private var cleanup: Task<Void, Never>?
    private var opening: Task<any DiveComputerDevice, Error>?

    var events: AsyncStream<DiveComputerSessionState> {
        let id = UUID()
        return AsyncStream { continuation in
            observers[id] = continuation
            continuation.yield(state)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.observers.removeValue(forKey: id) }
            }
        }
    }

    func attach(
        abort: @escaping () -> Void, open: @escaping @MainActor () async throws -> any DiveComputerDevice
    ) async throws {
        guard state == .detached || isFailed else {
            throw DiveComputerError(.busy, "A device session is already attached or preparing")
        }
        try Task.checkCancellation()
        let id = UUID()
        generation = id
        self.abort = abort
        setState(.preparing)
        do {
            await cleanup?.value
            guard generation == id else { throw CancellationError() }
            let pending = Task { try await open() }
            opening = pending
            let opened = try await withTaskCancellationHandler(
                operation: {
                    try await pending.value
                }, onCancel: { pending.cancel() })
            guard generation == id, !Task.isCancelled else {
                await opened.close()
                throw CancellationError()
            }
            opening = nil
            device = opened
            setState(.ready)
        } catch {
            if generation == id {
                opening = nil
                self.abort?()
                self.abort = nil
                setState(error is CancellationError ? .detached : .failed(Self.error(error)))
            }
            throw error
        }
    }

    func download(options: DiveDownloadOptions, progress: (@Sendable (DiveDownloadProgress) -> Void)?)
        async throws -> DiveDownload
    {
        guard state == .ready, let device else {
            throw DiveComputerError(.notReady, "The dive session is not ready to download")
        }
        let id = generation
        setState(.downloading)
        do {
            let result = try await device.download(options: options, progress: progress)
            guard generation == id else {
                throw DiveComputerError(.disconnected, "The device session ended during download")
            }
            setState(.ready)
            return result
        } catch {
            if generation == id {
                invalidate(state: error is CancellationError ? .detached : .failed(Self.error(error)))
            }
            throw error
        }
    }

    func syncTime(to date: Date, timeZone: TimeZone) async throws {
        guard state == .ready, let device else {
            throw DiveComputerError(.notReady, "The dive session is not ready to set the device clock")
        }
        let id = generation
        setState(.syncingTime)
        do {
            try await device.syncTime(to: date, timeZone: timeZone)
            guard generation == id else {
                throw DiveComputerError(.disconnected, "The device session ended while setting the clock")
            }
            setState(.ready)
        } catch let error as DiveComputerError where error.code == .unsupported && generation == id {
            // The device answered; the link and protocol session remain usable.
            setState(.ready)
            throw error
        } catch {
            if generation == id {
                invalidate(state: error is CancellationError ? .detached : .failed(Self.error(error)))
            }
            throw error
        }
    }

    func detach() { invalidate(state: .detached) }
    func disconnected() {
        // The device may drop the link in response to an orderly shutdown.
        // A closed/detached session must not turn that expected event into failure.
        guard state != .detached else { return }
        invalidate(state: .failed(.init(.disconnected, "Bluetooth device disconnected")))
    }
    func close() async {
        // An idle session can send the C driver's final shutdown packet before
        // notifications close. Detach/cancellation still abort immediately.
        if state == .ready, let attached = device {
            generation = UUID()
            device = nil
            let finish = abort
            abort = nil
            let previous = cleanup
            setState(.detached)
            cleanup = Task {
                await previous?.value
                await attached.close()
                finish?()
            }
        } else {
            detach()
        }
        await cleanup?.value
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
    private func invalidate(state: DiveComputerSessionState) {
        generation = UUID()
        abort?()
        abort = nil
        let pending = opening
        opening = nil
        pending?.cancel()
        let attached = device
        device = nil
        if pending != nil || attached != nil {
            let previous = cleanup
            cleanup = Task {
                await previous?.value
                if let pending, let lateDevice = try? await pending.value { await lateDevice.close() }
                await attached?.close()
            }
        }
        setState(state)
    }
    private func setState(_ state: DiveComputerSessionState) {
        guard self.state != state else { return }
        self.state = state
        observers.values.forEach { $0.yield(state) }
    }
    private static func error(_ error: Error) -> DiveComputerError {
        error as? DiveComputerError ?? .init(.protocolFailure, error.localizedDescription)
    }
    deinit { observers.values.forEach { $0.finish() } }
}

#if canImport(CoreBluetooth)
    /// Attaches to a peripheral connected by the host. Never creates a central,
    /// scans, connects, cancels a BLE link, or replaces the central's delegate.
    @MainActor
    public final class DiveComputerSession: DiveComputerSessionProviding {
        private let lifecycle = DiveSessionLifecycle()
        public var state: DiveComputerSessionState { lifecycle.state }
        public var events: AsyncStream<DiveComputerSessionState> { lifecycle.events }
        public init() {}

        /// Supply the queue used by the host central's delegates. The host must retain
        /// its central and peripheral, and call linkDidDisconnect on link loss.
        public func attach(
            to peripheral: CBPeripheral, identification: DiveComputerIdentification,
            descriptorOverride: DiveComputerDescriptor? = nil,
            callbackQueue: DispatchQueue = .main, timeout: TimeInterval = 15
        ) async throws {
            guard timeout.isFinite, timeout > 0, timeout <= 3600 else {
                throw DiveComputerError(.invalidArgument, "Setup timeout must be between 0 and 3600 seconds")
            }
            let descriptor = try identification.resolve(descriptorOverride: descriptorOverride)
            let attachment = CoreBluetoothAttachment(peripheral: peripheral, queue: callbackQueue)
            try await withTaskCancellationHandler(
                operation: {
                    try await lifecycle.attach(abort: { attachment.cancel() }) {
                        let characteristics = try await attachment.discover(timeout: timeout)
                        try Task.checkCancellation()
                        let sink = AttachmentStreamSink()
                        let streamSession = CoreBluetoothPeripheralSession(
                            peripheral: peripheral, characteristics: characteristics,
                            callbackQueue: callbackQueue, receivedDataHandler: { sink.stream?.receive($0) },
                            failureHandler: { sink.stream?.finish(status: $0) })
                        let stream = BLECustomStream(session: streamSession, readMode: .notificationPackets)
                        sink.stream = stream
                        attachment.install(streamSession)
                        try await streamSession.waitUntilReady(timeoutMilliseconds: Int(timeout * 1000))
                        let device = try await CBackedDiveComputer.open(
                            descriptor: descriptor, stream: stream)
                        return device
                    }
                }, onCancel: { attachment.cancel() })
        }

        public func download(
            options: DiveDownloadOptions = .init(),
            progress: (@Sendable (DiveDownloadProgress) -> Void)? = nil
        ) async throws -> DiveDownload {
            try await lifecycle.download(options: options, progress: progress)
        }
        public func syncTime(to date: Date, timeZone: TimeZone) async throws {
            try await lifecycle.syncTime(to: date, timeZone: timeZone)
        }
        public func detach() { lifecycle.detach() }
        /// Forward the host central's disconnection/power-loss event immediately.
        public func linkDidDisconnect() { lifecycle.disconnected() }
        public func close() async { await lifecycle.close() }
    }

    private final class AttachmentStreamSink: @unchecked Sendable {
        weak var stream: BLECustomStream?
    }
#endif
