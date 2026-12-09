import Foundation
import LibDiveComputer
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct ShearwaterCLI {
    @MainActor
    static func main() async {
        let task = Task { @MainActor in try await run() }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        defer { interrupt.cancel() }
        do {
            try await task.value
        } catch is CancellationError {
            FileHandle.standardError.write(Data("Cancelled. Connection closed.\n".utf8))
            exit(130)
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let options = try CLIOptions.parse(Array(CommandLine.arguments.dropFirst()))
        if options.command == .help { print(CLIOptions.usage); return }
        if options.command == .decode {
            let descriptor = try DiveComputerDescriptor.shearwater(product: options.product!)
            let data = try Data(contentsOf: URL(fileURLWithPath: options.input!))
            let dive = try DiveLogParser.parse(data: data, descriptor: descriptor)
            printDive(dive, index: 1)
            return
        }
        // Validate the product before touching Bluetooth or requesting permission.
        let descriptor = try options.product.map { try DiveComputerDescriptor.shearwater(product: $0) }
        if let descriptor, !options.dummy, !descriptor.supportsBLE {
            throw DiveComputerError("The selected product does not support BLE in the C library")
        }
        let transport: any CLITransport
        if options.dummy { transport = CLIDummyTransport() }
        else {
            #if canImport(CoreBluetooth)
            transport = CLIBluetoothTransport()
            #else
            throw DiveComputerError("Bluetooth requires macOS or iOS. Use --dummy for offline testing.")
            #endif
        }
        defer { transport.disconnect() }
        print(options.dummy ? "Scanning dummy devices..." : "Scanning dive-computer BLE devices for \(options.timeout)s...")
        let discoveries = try await transport.scan(timeout: options.timeout)
        for discovery in discoveries { print("\(discovery.id.uuidString)  \(discovery.name)  RSSI=\(discovery.rssi)\(discovery.isDummy ? "  [dummy]" : "")  [\(discovery.identification.state.rawValue)]") }
        if options.command == .scan {
            if discoveries.isEmpty { print("No dive computers found.") }
            return
        }
        let selected: DiveComputerDiscovery
        if let id = options.deviceID {
            guard let found = discoveries.first(where: { $0.id == id }) else { throw DiveComputerError("Selected device was not found during this scan") }
            selected = found
        } else {
            guard discoveries.count == 1, let found = discoveries.first else {
                throw DiveComputerError(discoveries.isEmpty ? "No dive computers found. Enable the dive computer's Bluetooth transfer mode and scan again." : "Multiple devices found; select one with --device <UUID>")
            }
            selected = found
        }
        let resolved = try selected.identification.resolve(descriptorOverride: descriptor)
        print("Connecting to \(selected.name) using \(resolved.product)...")
        let device = try await transport.connect(selected, descriptor: descriptor)
        if options.command == .syncTime {
            let now = Date(), zone = TimeZone.current
            do { try await device.syncTime(to: now, timeZone: zone) } catch {
                await device.close()
                throw error
            }
            await device.close()
            try Task.checkCancellation()
            let time = DiveDateTime(date: now, timeZone: zone)
            print(String(format: "Set device clock to %04d-%02d-%02d %02d:%02d:%02d", time.year, time.month, time.day,
                time.hour, time.minute, time.second) + " (\(zone.identifier), UTC offset \(time.timezoneOffsetSeconds ?? 0)s)")
            return
        }
        let download: DiveDownload
        do {
            download = try await device.download(options: .init(fingerprint: options.fingerprint, limit: options.limit), progress: {
                FileHandle.standardError.write(Data("Progress: \($0.current)/\($0.maximum), \($0.downloadedDives) dives\n".utf8))
            })
        } catch {
            await device.close()
            throw error
        }
        await device.close()
        try Task.checkCancellation()
        if let info = download.deviceInfo { print("Device info: model=\(info.model) firmware=\(info.firmware) serial=\(String(format: "%08X", info.serial))") }
        for (index, dive) in download.dives.enumerated() { printDive(dive, index: index + 1) }
        let directory = try save(download, under: options.output)
        print("Downloaded \(download.dives.count) dive(s). Saved to \(directory.path)")
        if let fingerprint = download.latestFingerprint { print("Latest fingerprint: \(fingerprint.hexString)") }
        if download.limitReached { print("Download limit reached; older dives may remain. Save a sync checkpoint after a complete download.") }
    }

    private static func save(_ download: DiveDownload, under path: String) throws -> URL {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = "download-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for (index, dive) in download.dives.enumerated() {
            let filename = String(format: "dive-%03d", index + 1) + "-\(dive.fingerprint.hexString).bin"
            try dive.rawData.write(to: directory.appendingPathComponent(filename), options: .atomic)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(download).write(to: directory.appendingPathComponent("download.json"), options: .atomic)
        return directory
    }

    private static func printDive(_ dive: DiveLog, index: Int) {
        print("Dive \(index): \(dive.rawData.count) bytes, \(dive.samples.count) samples, \(dive.tanks.count) tanks")
        if let duration = dive.duration { print("  Duration: \(Int(duration))s") }
        if let depth = dive.maxDepthMeters { print(String(format: "  Max depth: %.2f m", depth)) }
        if let date = dive.dateTime {
            let timezone = date.timezoneOffsetSeconds.map { "UTC offset \($0)s" } ?? "timezone unknown"
            print(String(format: "  Date: %04d-%02d-%02d %02d:%02d:%02d", date.year, date.month, date.day, date.hour, date.minute, date.second) + " (\(timezone))")
        }
        if !dive.fingerprint.isEmpty { print("  Fingerprint: \(dive.fingerprint.hexString)") }
        print("  Pressure samples: \(dive.samples.reduce(0) { $0 + $1.pressures.count })")
    }
}
