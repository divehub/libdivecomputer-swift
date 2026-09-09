import Clibdivecomputer
import Foundation

@main
struct DCTool {
    static func main() {
        do {
            let command = try CommandLineOptions.parse(Array(CommandLine.arguments.dropFirst()))
            switch command {
            case .help:
                print(Self.usage)
            case .listShearwater:
                try ShearwaterDescriptorStore.withContext { context in
                    let descriptors = try ShearwaterDescriptorStore.listDescriptors(context: context)
                    for descriptor in descriptors {
                        print("\(descriptor.product)\tfamily=\(descriptor.familyName)\tmodel=\(descriptor.model)")
                    }
                }
            case .decodeShearwater(let selection, let path):
                try ShearwaterDescriptorStore.withContext { context in
                    let descriptor = try ShearwaterDescriptorStore.findDescriptor(context: context, selection: selection)
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    let summary = try ShearwaterRawLogDecoder.decode(data: data, descriptor: descriptor, context: context)
                    print(summary.render(path: path, descriptor: descriptor))
                }
            }
        } catch let error as DCToolError {
            FileHandle.standardError.writeLine("error: \(error.message)")
            exit(EXIT_FAILURE)
        } catch {
            FileHandle.standardError.writeLine("error: \(error.localizedDescription)")
            exit(EXIT_FAILURE)
        }
    }

    static let usage = """
    Usage:
      dctool list-shearwater
      dctool decode-shearwater --product <name> <raw-log>
      dctool decode-shearwater --family predator --model 2 <raw-log>
      dctool decode-shearwater --family petrel --model <number> <raw-log>

    Examples:
      swift run dctool list-shearwater
      swift run dctool decode-shearwater --product "Perdix AI" dive.raw
      swift run dctool decode-shearwater --family petrel --model 6 dive.raw
    """
}

private enum Command {
    case help
    case listShearwater
    case decodeShearwater(DescriptorSelection, String)
}

private enum DescriptorSelection {
    case product(String)
    case familyModel(ShearwaterFamily, UInt32)
}

private enum ShearwaterFamily: String {
    case predator
    case petrel

    var dcFamily: dc_family_t {
        switch self {
        case .predator:
            return DC_FAMILY_SHEARWATER_PREDATOR
        case .petrel:
            return DC_FAMILY_SHEARWATER_PETREL
        }
    }
}

private struct CommandLineOptions {
    static func parse(_ arguments: [String]) throws -> Command {
        guard let command = arguments.first else {
            return .help
        }

        switch command {
        case "-h", "--help", "help":
            return .help
        case "list-shearwater":
            guard arguments.count == 1 else {
                throw DCToolError("list-shearwater does not accept extra arguments")
            }
            return .listShearwater
        case "decode-shearwater":
            return try parseDecodeShearwater(Array(arguments.dropFirst()))
        default:
            throw DCToolError("unknown command '\(command)'\n\n\(DCTool.usage)")
        }
    }

    private static func parseDecodeShearwater(_ arguments: [String]) throws -> Command {
        var product: String?
        var family: ShearwaterFamily?
        var model: UInt32?
        var files: [String] = []
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--product":
                index += 1
                guard index < arguments.count else {
                    throw DCToolError("--product requires a value")
                }
                product = arguments[index]
            case "--family":
                index += 1
                guard index < arguments.count else {
                    throw DCToolError("--family requires predator or petrel")
                }
                guard let parsed = ShearwaterFamily(rawValue: arguments[index].lowercased()) else {
                    throw DCToolError("--family must be predator or petrel")
                }
                family = parsed
            case "--model":
                index += 1
                guard index < arguments.count else {
                    throw DCToolError("--model requires a number")
                }
                guard let parsed = UInt32(arguments[index]) else {
                    throw DCToolError("--model must be a number")
                }
                model = parsed
            case "-h", "--help":
                return .help
            default:
                if argument.hasPrefix("-") {
                    throw DCToolError("unknown option '\(argument)'")
                }
                files.append(argument)
            }
            index += 1
        }

        guard files.count == 1, let file = files.first else {
            throw DCToolError("decode-shearwater requires exactly one raw-log path")
        }

        if let product {
            if family != nil || model != nil {
                throw DCToolError("use either --product or --family with --model, not both")
            }
            return .decodeShearwater(.product(product), file)
        }

        guard let family, let model else {
            throw DCToolError("decode-shearwater requires --product, or both --family and --model")
        }
        return .decodeShearwater(.familyModel(family, model), file)
    }
}

private struct ShearwaterDescriptor {
    let pointer: OpaquePointer
    let vendor: String
    let product: String
    let family: dc_family_t
    let model: UInt32

    var familyName: String {
        switch family {
        case DC_FAMILY_SHEARWATER_PREDATOR:
            return "predator"
        case DC_FAMILY_SHEARWATER_PETREL:
            return "petrel"
        default:
            return "unknown"
        }
    }
}

private enum ShearwaterDescriptorStore {
    static func withContext<T>(_ body: (OpaquePointer?) throws -> T) throws -> T {
        var context: OpaquePointer?
        let status = dc_context_new(&context)
        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_context_new failed: \(statusDescription(status))")
        }
        defer { _ = dc_context_free(context) }
        return try body(context)
    }

    static func listDescriptors(context: OpaquePointer?) throws -> [ShearwaterDescriptor] {
        var iterator: OpaquePointer?
        let status = dc_descriptor_iterator_new(&iterator, context)
        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_descriptor_iterator_new failed: \(statusDescription(status))")
        }
        defer { _ = dc_iterator_free(iterator) }

        var descriptors: [ShearwaterDescriptor] = []
        while true {
            var descriptor: OpaquePointer?
            let nextStatus = dc_iterator_next(iterator, &descriptor)
            if nextStatus == DC_STATUS_DONE {
                break
            }
            guard nextStatus == DC_STATUS_SUCCESS else {
                throw DCToolError("dc_iterator_next failed: \(statusDescription(nextStatus))")
            }
            guard let converted = convert(descriptor), converted.vendor == "Shearwater" else {
                continue
            }
            descriptors.append(converted)
        }
        return descriptors
    }

    static func findDescriptor(context: OpaquePointer?, selection: DescriptorSelection) throws -> ShearwaterDescriptor {
        let descriptors = try listDescriptors(context: context)
        switch selection {
        case .product(let product):
            let matches = descriptors.filter { $0.product.caseInsensitiveCompare(product) == .orderedSame }
            guard let match = matches.first else {
                throw DCToolError("no Shearwater descriptor found for product '\(product)'; run 'dctool list-shearwater'")
            }
            return match
        case .familyModel(let family, let model):
            let matches = descriptors.filter { $0.family == family.dcFamily && $0.model == model }
            guard let match = matches.first else {
                throw DCToolError("no Shearwater descriptor found for family=\(family.rawValue) model=\(model); run 'dctool list-shearwater'")
            }
            return match
        }
    }

    private static func convert(_ descriptor: OpaquePointer?) -> ShearwaterDescriptor? {
        guard let descriptor,
              let vendorPointer = dc_descriptor_get_vendor(descriptor),
              let productPointer = dc_descriptor_get_product(descriptor) else {
            return nil
        }

        return ShearwaterDescriptor(
            pointer: descriptor,
            vendor: String(cString: vendorPointer),
            product: String(cString: productPointer),
            family: dc_descriptor_get_type(descriptor),
            model: UInt32(dc_descriptor_get_model(descriptor))
        )
    }
}

private struct ShearwaterRawLogSummary {
    var byteCount: Int
    var datetime: FieldValue<String>
    var divetime: FieldValue<UInt32>
    var maxDepthMeters: FieldValue<Double>
    var gasmixCount: FieldValue<UInt32>
    var tanks: FieldValue<[TankSummary]>
    var sampleStats: SampleStats

    func render(path: String, descriptor: ShearwaterDescriptor) -> String {
        var lines = [
            "device: \(descriptor.vendor) \(descriptor.product) (family=\(descriptor.familyName) model=\(descriptor.model))",
            "file: \(path)",
            "size: \(byteCount) bytes",
            "datetime: \(datetime.render { $0 })",
            "divetime: \(divetime.render(formatDuration))",
            "maxdepth: \(maxDepthMeters.render { String(format: "%.2f m", $0) })",
            "gasmixes: \(gasmixCount.render { String($0) })",
            "tanks: \(tanks.render { String($0.count) })",
        ]

        if case .value(let tankSummaries) = tanks {
            lines.append(contentsOf: tankSummaries.map(\.renderedLine))
        }

        lines.append("samples: \(sampleStats.sampleRows)")
        lines.append("pressure samples: \(sampleStats.pressureSamples)")
        if sampleStats.pressureSamples > 0 {
            lines.append("pressure tanks: \(sampleStats.pressureTankIndexes.map(String.init).joined(separator: ","))")
            lines.append(contentsOf: sampleStats.pressureSummaries)
        }

        return lines.joined(separator: "\n")
    }
}

private struct TankSummary {
    var index: UInt32
    var beginPressureBar: Double
    var endPressureBar: Double
    var usage: dc_usage_t

    var renderedLine: String {
        "tank[\(index)]: begin=\(formatPressure(beginPressureBar)) end=\(formatPressure(endPressureBar)) usage=\(formatUsage(usage))"
    }
}

private struct SampleStats {
    var sampleRows: UInt32
    var pressureSamples: UInt32
    var pressureTankIndexes: [UInt32]
    var pressureSummaries: [String]
}

private enum FieldValue<T> {
    case value(T)
    case unsupported

    func render(_ formatter: (T) -> String) -> String {
        switch self {
        case .value(let value):
            return formatter(value)
        case .unsupported:
            return "unsupported"
        }
    }
}

private enum ShearwaterRawLogDecoder {
    static func decode(data: Data, descriptor: ShearwaterDescriptor, context: OpaquePointer?) throws -> ShearwaterRawLogSummary {
        var parser: OpaquePointer?
        let createStatus = data.withUnsafeBytes { bytes in
            dc_parser_new2(
                &parser,
                context,
                descriptor.pointer,
                bytes.bindMemory(to: UInt8.self).baseAddress,
                data.count
            )
        }
        guard createStatus == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_new2 failed: \(statusDescription(createStatus))")
        }
        defer { _ = dc_parser_destroy(parser) }

        return ShearwaterRawLogSummary(
            byteCount: data.count,
            datetime: try parseDatetime(parser),
            divetime: try parseUInt32Field(parser, DC_FIELD_DIVETIME, name: "divetime"),
            maxDepthMeters: try parseDoubleField(parser, DC_FIELD_MAXDEPTH, name: "max depth"),
            gasmixCount: try parseUInt32Field(parser, DC_FIELD_GASMIX_COUNT, name: "gas mix count"),
            tanks: try parseTanks(parser),
            sampleStats: try collectSampleStats(parser)
        )
    }

    private static func parseDatetime(_ parser: OpaquePointer?) throws -> FieldValue<String> {
        var datetime = dc_datetime_t()
        let status = dc_parser_get_datetime(parser, &datetime)
        if status == DC_STATUS_UNSUPPORTED {
            return .unsupported
        }
        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_get_datetime failed: \(statusDescription(status))")
        }

        let timezone: String
        if datetime.timezone == Int32.min {
            timezone = ""
        } else {
            let sign = datetime.timezone >= 0 ? "+" : "-"
            let absSeconds = abs(Int(datetime.timezone))
            timezone = String(format: " %@%02d:%02d", sign, absSeconds / 3600, (absSeconds % 3600) / 60)
        }

        return .value(String(
            format: "%04d-%02d-%02d %02d:%02d:%02d%@",
            datetime.year,
            datetime.month,
            datetime.day,
            datetime.hour,
            datetime.minute,
            datetime.second,
            timezone
        ))
    }

    private static func parseUInt32Field(_ parser: OpaquePointer?, _ field: dc_field_type_t, name: String) throws -> FieldValue<UInt32> {
        var value: UInt32 = 0
        let status = dc_parser_get_field(parser, field, 0, &value)
        if status == DC_STATUS_UNSUPPORTED {
            return .unsupported
        }
        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_get_field(\(name)) failed: \(statusDescription(status))")
        }
        return .value(value)
    }

    private static func parseDoubleField(_ parser: OpaquePointer?, _ field: dc_field_type_t, name: String) throws -> FieldValue<Double> {
        var value = 0.0
        let status = dc_parser_get_field(parser, field, 0, &value)
        if status == DC_STATUS_UNSUPPORTED {
            return .unsupported
        }
        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_get_field(\(name)) failed: \(statusDescription(status))")
        }
        return .value(value)
    }

    private static func parseTanks(_ parser: OpaquePointer?) throws -> FieldValue<[TankSummary]> {
        var tankCount: UInt32 = 0
        let countStatus = dc_parser_get_field(parser, DC_FIELD_TANK_COUNT, 0, &tankCount)
        if countStatus == DC_STATUS_UNSUPPORTED {
            return .unsupported
        }
        guard countStatus == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_get_field(tank count) failed: \(statusDescription(countStatus))")
        }

        var tanks: [TankSummary] = []
        for index in 0..<tankCount {
            var tank = dc_tank_t()
            let status = dc_parser_get_field(parser, DC_FIELD_TANK, index, &tank)
            guard status == DC_STATUS_SUCCESS else {
                throw DCToolError("dc_parser_get_field(tank \(index)) failed: \(statusDescription(status))")
            }
            tanks.append(TankSummary(
                index: index,
                beginPressureBar: tank.beginpressure,
                endPressureBar: tank.endpressure,
                usage: tank.usage
            ))
        }
        return .value(tanks)
    }

    private static func collectSampleStats(_ parser: OpaquePointer?) throws -> SampleStats {
        final class Collector {
            var sampleRows: UInt32 = 0
            var pressureSamples: UInt32 = 0
            var tankIndexes: Set<UInt32> = []
            var firstPressure: [UInt32: Double] = [:]
            var lastPressure: [UInt32: Double] = [:]
        }

        let collector = Collector()
        let userdata = Unmanaged.passUnretained(collector).toOpaque()
        let status = dc_parser_samples_foreach(parser, { type, value, userdata in
            guard let userdata else { return }
            let collector = Unmanaged<Collector>.fromOpaque(userdata).takeUnretainedValue()
            if type == DC_SAMPLE_TIME {
                collector.sampleRows += 1
            } else if type == DC_SAMPLE_PRESSURE, let value {
                let pressure = value.pointee.pressure
                let tank = UInt32(pressure.tank)
                collector.pressureSamples += 1
                collector.tankIndexes.insert(tank)
                if collector.firstPressure[tank] == nil {
                    collector.firstPressure[tank] = pressure.value
                }
                collector.lastPressure[tank] = pressure.value
            }
        }, userdata)

        guard status == DC_STATUS_SUCCESS else {
            throw DCToolError("dc_parser_samples_foreach failed: \(statusDescription(status))")
        }

        let tankIndexes = collector.tankIndexes.sorted()
        return SampleStats(
            sampleRows: collector.sampleRows,
            pressureSamples: collector.pressureSamples,
            pressureTankIndexes: tankIndexes,
            pressureSummaries: tankIndexes.map { tank in
                "pressure tank[\(tank)]: first=\(formatPressure(collector.firstPressure[tank] ?? 0)) last=\(formatPressure(collector.lastPressure[tank] ?? 0))"
            }
        )
    }
}

private struct DCToolError: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

private func formatDuration(_ seconds: UInt32) -> String {
    String(format: "%02u:%02u:%02u", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
}

private func formatPressure(_ bar: Double) -> String {
    String(format: "%.2f bar", bar)
}

private func formatUsage(_ usage: dc_usage_t) -> String {
    switch usage {
    case DC_USAGE_NONE:
        return "none"
    case DC_USAGE_OXYGEN:
        return "oxygen"
    case DC_USAGE_DILUENT:
        return "diluent"
    case DC_USAGE_SIDEMOUNT:
        return "sidemount"
    default:
        return "unknown"
    }
}

private func statusDescription(_ status: dc_status_t) -> String {
    switch status {
    case DC_STATUS_SUCCESS:
        return "success (0)"
    case DC_STATUS_DONE:
        return "done (1)"
    case DC_STATUS_UNSUPPORTED:
        return "unsupported (-1)"
    case DC_STATUS_INVALIDARGS:
        return "invalid arguments (-2)"
    case DC_STATUS_NOMEMORY:
        return "no memory (-3)"
    case DC_STATUS_NODEVICE:
        return "no device (-4)"
    case DC_STATUS_NOACCESS:
        return "no access (-5)"
    case DC_STATUS_IO:
        return "I/O error (-6)"
    case DC_STATUS_TIMEOUT:
        return "timeout (-7)"
    case DC_STATUS_PROTOCOL:
        return "protocol error (-8)"
    case DC_STATUS_DATAFORMAT:
        return "data format error (-9)"
    case DC_STATUS_CANCELLED:
        return "cancelled (-10)"
    default:
        return "unknown (\(status.rawValue))"
    }
}

private extension FileHandle {
    func writeLine(_ line: String) {
        if let data = "\(line)\n".data(using: .utf8) {
            write(data)
        }
    }
}
