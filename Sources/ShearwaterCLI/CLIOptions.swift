import Foundation
import LibDiveComputer

struct CLIOptions {
    enum Command: String { case scan, download, decode, help, syncTime = "sync-time" }
    var command: Command = .help
    var dummy = false
    var product: String?
    var deviceID: UUID?
    var timeout: TimeInterval = 10
    var limit: Int?
    var fingerprint = Data()
    var output = "dives"
    var input: String?

    static func parse(_ arguments: [String]) throws -> Self {
        guard let first = arguments.first else { return Self() }
        if ["help", "--help", "-h"].contains(first) { return Self() }
        guard let command = Command(rawValue: first), command != .help else { throw DiveComputerError("Unknown command '\(first)'") }
        var result = Self()
        result.command = command
        var index = 1
        var seen = Set<String>()
        while index < arguments.count {
            let option = arguments[index]
            if option == "--help" || option == "-h" { return Self() }
            if option == "--dummy" {
                guard seen.insert(option).inserted else { throw DiveComputerError("Duplicate option \(option)") }
                result.dummy = true
                index += 1
                continue
            }
            if !option.hasPrefix("-") {
                guard command == .decode, result.input == nil else { throw DiveComputerError("Unexpected argument '\(option)'") }
                result.input = option
                index += 1
                continue
            }
            let allowed = ["--product", "--device", "--timeout", "--limit", "--fingerprint", "--output"]
            guard allowed.contains(option) else { throw DiveComputerError("Unknown option '\(option)'") }
            guard seen.insert(option).inserted else { throw DiveComputerError("Duplicate option \(option)") }
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw DiveComputerError("\(option) requires a value") }
            let value = arguments[index]
            switch option {
            case "--product": result.product = value
            case "--device":
                guard let id = UUID(uuidString: value) else { throw DiveComputerError("--device requires a UUID from scan") }
                result.deviceID = id
            case "--timeout":
                guard let timeout = Double(value), timeout.isFinite, timeout > 0, timeout <= 3_600 else {
                    throw DiveComputerError("--timeout must be between 0 and 3600 seconds")
                }
                result.timeout = timeout
            case "--limit":
                guard let limit = Int(value), limit > 0 else { throw DiveComputerError("--limit must be a positive integer") }
                result.limit = limit
            case "--fingerprint": result.fingerprint = try Data(hexString: value)
            case "--output": result.output = value
            default: break
            }
            index += 1
        }
        let allowed: Set<String>
        switch command {
        case .scan: allowed = ["--dummy", "--timeout"]
        case .decode: allowed = ["--product"]
        case .download: allowed = ["--dummy", "--timeout", "--product", "--device", "--limit", "--fingerprint", "--output"]
        case .syncTime: allowed = ["--dummy", "--timeout", "--product", "--device"]
        case .help: allowed = []
        }
        if let invalid = seen.subtracting(allowed).sorted().first { throw DiveComputerError("\(invalid) is not valid for \(command.rawValue)") }
        if [.download, .syncTime].contains(command) && result.dummy && result.product == nil { result.product = "Teric" }
        if command == .decode {
            guard result.product != nil else { throw DiveComputerError("--product is required; run dctool list-shearwater") }
        }
        if command == .decode && result.input == nil { throw DiveComputerError("decode requires a raw-log path") }
        if result.dummy, result.product?.caseInsensitiveCompare("Teric") != .orderedSame, [.download, .syncTime].contains(command) {
            throw DiveComputerError("The bundled dummy fixture uses --product Teric")
        }
        return result
    }

    static let usage = """
    Usage:
      shearwater-cli scan [--timeout 10] [--dummy]
      shearwater-cli download [--product <name>] [--device <UUID>] [--timeout 10]
                             [--limit <count>] [--fingerprint <hex>] [--output <directory>]
      shearwater-cli download --dummy [--limit <count>] [--fingerprint <hex>] [--output <directory>]
      shearwater-cli sync-time [--product <name>] [--device <UUID>] [--timeout 10] [--dummy]
      shearwater-cli decode --product <name> <raw-log>

    Product is resolved from the BLE profile; --product overrides the opening descriptor.
    Scan reports every matching device. Download requires --device if more than one is found.
    Each download creates a new subdirectory containing raw .bin files and parsed download.json.
    Fingerprints are opaque bytes printed as hex; reuse the latest fingerprint for incremental sync.
    sync-time sets the device clock to this Mac's current time and time zone.
    Ctrl-C cancels a transfer and closes the connection.

    Examples:
      swift run shearwater-cli scan --dummy
      swift run shearwater-cli download --dummy --output /tmp/dummy-dives
      swift run shearwater-cli download --product Teric --limit 1
      swift run shearwater-cli decode --product Teric examples/divelogs/teric.bin
    """
}
