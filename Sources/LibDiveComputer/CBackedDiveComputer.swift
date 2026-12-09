import Foundation
import Clibdivecomputer

/// Owns the C context/device/stream and serializes their use off the Bluetooth
/// callback queue. Closing or cancelling a transfer makes this connection unusable.
final class CBackedDiveComputer: DiveComputerDevice, @unchecked Sendable {
    let descriptor: DiveComputerDescriptor
    private let queue = DispatchQueue(label: "LibDiveComputer.device")
    private let stream: BLECustomStream
    private let onClose: @Sendable () -> Void
    private let state = NSLock()
    private var active: DownloadCancellation?
    private var isClosed = false
    // Only touched on queue, after opening has finished.
    private var context: OpaquePointer?
    private var device: OpaquePointer?
    private var iostream: OpaquePointer?
    private var didCloseHandles = false

    private init(descriptor: DiveComputerDescriptor, stream: BLECustomStream, onClose: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor
        self.stream = stream
        self.onClose = onClose
    }

    /// Takes ownership of the supplied stream, including on failure.
    static func open(descriptor: DiveComputerDescriptor, stream: BLECustomStream,
                            onClose: @escaping @Sendable () -> Void = {}) async throws -> CBackedDiveComputer {
        let result = CBackedDiveComputer(descriptor: descriptor, stream: stream, onClose: onClose)
        do {
            try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                try await result.perform {
                    guard descriptor.supportsBLE else { throw DiveComputerError("Descriptor does not support BLE") }
                    try checkDC(dc_context_new(&result.context), "Create context")
                    let opened = stream.open(context: result.context)
                    try checkDC(opened.status, "Open BLE stream")
                    result.iostream = opened.iostream
                    try descriptor.withPointer { pointer in
                        try checkDC(dc_device_open(&result.device, result.context, pointer, result.iostream), "Open device")
                    }
                }
            }, onCancel: { stream.cancel() })
            try Task.checkCancellation()
            return result
        } catch {
            await result.close()
            try Task.checkCancellation()
            throw error
        }
    }

    func download(options: DiveDownloadOptions = .init(),
                         progress: (@Sendable (DiveDownloadProgress) -> Void)? = nil) async throws -> DiveDownload {
        try options.validate()
        let cancellation = try beginOperation()
        defer { endOperation(cancellation) }
        return try await withTaskCancellationHandler(operation: {
            try await perform {
                try cancellation.check()
                let callback = DownloadCallbacks(options: options, descriptor: self.descriptor, progress: progress,
                                                 cancellation: cancellation)
                let userdata = Unmanaged.passUnretained(callback).toOpaque()
                try checkDC(dc_device_set_cancel(self.device, { userdata in
                    guard let userdata else { return 1 }
                    return Unmanaged<DownloadCallbacks>.fromOpaque(userdata).takeUnretainedValue().cancellation.cancelled ? 1 : 0
                }, userdata), "Install cancellation")
                defer {
                    dc_device_set_cancel(self.device, nil, nil)
                    dc_device_set_events(self.device, 0, nil, nil)
                }
                let events = DC_EVENT_PROGRESS.rawValue | DC_EVENT_DEVINFO.rawValue
                try checkDC(dc_device_set_events(self.device, events, { _, event, data, userdata in
                    guard let data, let userdata else { return }
                    let state = Unmanaged<DownloadCallbacks>.fromOpaque(userdata).takeUnretainedValue()
                    if event == DC_EVENT_PROGRESS {
                        let value = data.load(as: dc_event_progress_t.self)
                        state.progress?(.init(current: value.current, maximum: value.maximum, downloadedDives: state.dives.count))
                    } else if event == DC_EVENT_DEVINFO {
                        let value = data.load(as: dc_event_devinfo_t.self)
                        state.info = .init(model: value.model, firmware: value.firmware, serial: value.serial)
                    }
                }, userdata), "Install events")
                try options.fingerprint.withUnsafeBytes { bytes in
                    try checkDC(dc_device_set_fingerprint(self.device,
                        bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count)), "Set fingerprint")
                }
                callback.device = self.device
                let status = dc_device_foreach(self.device, { data, size, fingerprint, fingerprintSize, userdata in
                    guard let data, let userdata else { return 0 }
                    let state = Unmanaged<DownloadCallbacks>.fromOpaque(userdata).takeUnretainedValue()
                    if state.cancellation.cancelled { return 0 }
                    do {
                        let bytes = Data(bytes: data, count: Int(size))
                        let fp = fingerprint.map { Data(bytes: $0, count: Int(fingerprintSize)) } ?? Data()
                        var parser: OpaquePointer?
                        try checkDC(dc_parser_new(&parser, state.device, data, Int(size)), "Create device parser")
                        defer { dc_parser_destroy(parser) }
                        state.dives.append(try DiveLogParser.parse(parser: parser, data: bytes, descriptor: state.descriptor, fingerprint: fp))
                        return state.options.limit.map { state.dives.count < $0 ? 1 : 0 } ?? 1
                    } catch {
                        state.error = error
                        return 0
                    }
                }, userdata)
                try cancellation.check()
                if let error = callback.error { throw error }
                try checkDC(status, "Download dives")
                // Record the actual model so `DiveLog.decode` reproduces this parse.
                let actual = try self.descriptor.resolved(model: callback.info?.model)
                if actual != self.descriptor {
                    for index in callback.dives.indices { callback.dives[index].source = .libdivecomputer(actual) }
                }
                return DiveDownload(descriptor: self.descriptor, deviceInfo: callback.info, dives: callback.dives,
                    limitReached: options.limit.map { callback.dives.count >= $0 } ?? false)
            }
        }, onCancel: { cancellation.cancel() })
    }

    func syncTime(to date: Date, timeZone: TimeZone) async throws {
        let wallClock = DiveDateTime(date: date, timeZone: timeZone)
        let cancellation = try beginOperation()
        defer { endOperation(cancellation) }
        try await withTaskCancellationHandler(operation: {
            try await perform {
                try cancellation.check()
                let userdata = Unmanaged.passUnretained(cancellation).toOpaque()
                try checkDC(dc_device_set_cancel(self.device, { userdata in
                    guard let userdata else { return 1 }
                    return Unmanaged<DownloadCancellation>.fromOpaque(userdata).takeUnretainedValue().cancelled ? 1 : 0
                }, userdata), "Install cancellation")
                defer { dc_device_set_cancel(self.device, nil, nil) }
                var value = dc_datetime_t(
                    year: Int32(wallClock.year), month: Int32(wallClock.month), day: Int32(wallClock.day),
                    hour: Int32(wallClock.hour), minute: Int32(wallClock.minute), second: Int32(wallClock.second),
                    timezone: Int32(wallClock.timezoneOffsetSeconds ?? 0))
                // The C driver picks the device's clock register: Shearwater Teric
                // stores UTC plus this offset; other models store local wall time.
                let status = dc_device_timesync(self.device, &value)
                try cancellation.check()
                if status == DC_STATUS_UNSUPPORTED {
                    throw DiveComputerError(.unsupported, "This dive computer does not support setting its clock")
                }
                try checkDC(status, "Sync time")
            }
        }, onCancel: { cancellation.cancel() })
    }

    func close() async {
        let cancellation = markClosed()
        cancellation?.cancel()
        _ = try? await perform { self.closeHandles() }
    }

    private func beginOperation() throws -> DownloadCancellation {
        state.lock()
        defer { state.unlock() }
        guard !isClosed else { throw DiveComputerError("Device is closed") }
        guard active == nil else { throw DiveComputerError(.busy, "A device operation is already running") }
        let cancellation = DownloadCancellation { [stream] in stream.cancel() }
        active = cancellation
        return cancellation
    }

    private func endOperation(_ cancellation: DownloadCancellation) {
        cancellation.complete()
        state.lock()
        active = nil
        if cancellation.cancelled { isClosed = true }
        state.unlock()
    }

    private func markClosed() -> DownloadCancellation? {
        state.lock()
        defer { state.unlock() }
        isClosed = true
        return active
    }

    private func closeHandles() {
        guard !didCloseHandles else { return }
        didCloseHandles = true
        if let device { Self.closeDevice(device, stream: stream); self.device = nil }
        if let iostream { dc_iostream_close(iostream); self.iostream = nil }
        else { _ = stream.handleClose() }
        if let context { dc_context_free(context); self.context = nil }
        onClose()
    }

    private static func closeDevice(_ device: OpaquePointer, stream: BLECustomStream) {
        // Shearwater's shutdown command has no protocol response. A successful
        // C close can mean its last BLE write was only queued. Keep notifications
        // and the host link alive briefly before the iostream releases them.
        // Failed/cancelled connections still close immediately.
        if dc_device_close(device) == DC_STATUS_SUCCESS {
            _ = stream.finishPendingWrites(timeoutMilliseconds: 500)
        }
    }

    private func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    deinit {
        guard !didCloseHandles else { return }
        let device = device, iostream = iostream, context = context
        let stream = stream, onClose = onClose
        queue.async {
            if let device { Self.closeDevice(device, stream: stream) }
            if let iostream { dc_iostream_close(iostream) }
            else { _ = stream.handleClose() }
            if let context { dc_context_free(context) }
            onClose()
        }
    }
}

private final class DownloadCallbacks {
    let options: DiveDownloadOptions
    let descriptor: DiveComputerDescriptor
    let progress: (@Sendable (DiveDownloadProgress) -> Void)?
    let cancellation: DownloadCancellation
    var device: OpaquePointer?
    var dives: [DiveLog] = []
    var info: DiveComputerInfo?
    var error: Error?

    init(options: DiveDownloadOptions, descriptor: DiveComputerDescriptor,
         progress: (@Sendable (DiveDownloadProgress) -> Void)?, cancellation: DownloadCancellation) {
        self.options = options
        self.descriptor = descriptor
        self.progress = progress
        self.cancellation = cancellation
    }
}

private final class DownloadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var action: (() -> Void)?
    init(action: @escaping () -> Void) { self.action = action }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return isCancelled }
    func check() throws { if cancelled { throw CancellationError() } }
    func cancel() {
        lock.lock()
        guard let action else { lock.unlock(); return }
        isCancelled = true
        self.action = nil
        // Complete cancellation before permitting the next operation to start.
        action()
        lock.unlock()
    }
    func complete() { lock.lock(); action = nil; lock.unlock() }
}
