import Clibdivecomputer
import Foundation

#if canImport(CoreBluetooth)
    import CoreBluetooth
#endif

public enum ShearwaterBLE {
    public static let serviceUUID = UUID(uuidString: "FE25C237-0ECE-443C-B0AA-E02033E7029D")!
}

/// Advertisement values only; creating or identifying one never accesses Bluetooth.
public struct DiveComputerAdvertisement: Sendable, Equatable {
    public let id: UUID
    public let localName: String?
    public let peripheralName: String?
    public let rssi: Int
    public let serviceUUIDs: [String]
    public let manufacturerData: Data?
    public let serviceData: [String: Data]
    public var name: String? { localName ?? peripheralName }

    public init(
        id: UUID, localName: String? = nil, peripheralName: String? = nil,
        rssi: Int, serviceUUIDs: [String], manufacturerData: Data? = nil,
        serviceData: [String: Data] = [:]
    ) {
        self.id = id
        self.localName = localName
        self.peripheralName = peripheralName
        self.rssi = rssi
        self.serviceUUIDs = serviceUUIDs
        self.manufacturerData = manufacturerData
        self.serviceData = serviceData
    }
}

public enum DiveComputerIdentificationState: String, Sendable, Codable {
    case supported, unsupported, ambiguous, unrecognized
}

public struct DiveComputerIdentification: Sendable, Equatable {
    public let state: DiveComputerIdentificationState
    public let profileIDs: [String]
    public let candidates: [DiveComputerDescriptor]
    /// A safe opening descriptor, not a claim about the exact advertised model.
    public let openingDescriptor: DiveComputerDescriptor?

    public func resolve(descriptorOverride: DiveComputerDescriptor? = nil) throws -> DiveComputerDescriptor {
        guard (state == .supported || state == .ambiguous), profileIDs == ["shearwater"] else {
            throw DiveComputerError(
                state == .ambiguous ? .ambiguousDevice : .unsupportedProfile,
                "No supported, unambiguous BLE transfer profile for this advertisement")
        }
        if let descriptorOverride {
            guard candidates.contains(descriptorOverride) else {
                throw DiveComputerError(
                    .invalidArgument, "The descriptor override does not match the discovered BLE profile")
            }
            return descriptorOverride
        }
        guard state == .supported, let openingDescriptor else {
            throw DiveComputerError(.ambiguousDevice, "Select a descriptor explicitly for this device")
        }
        return openingDescriptor
    }
}

public struct DiveComputerDiscovery: Identifiable, Sendable, Equatable {
    public let advertisement: DiveComputerAdvertisement
    public let identification: DiveComputerIdentification
    public let isDummy: Bool
    public var id: UUID { advertisement.id }
    public var name: String { advertisement.name ?? "Dive computer" }
    public var rssi: Int { advertisement.rssi }

    public init(
        advertisement: DiveComputerAdvertisement, identification: DiveComputerIdentification,
        isDummy: Bool = false
    ) {
        self.advertisement = advertisement
        self.identification = identification
        self.isDummy = isDummy
    }
}

/// Profile data complements the upstream C descriptor catalog; it does not duplicate it.
public enum DiveComputerDiscoveryRules {
    private struct Profile {
        let id: String
        let services: [String]
        let families: [UInt32]
        let requiresName: Bool
        init(_ id: String, _ services: [String], _ families: [dc_family_t], requiresName: Bool = false) {
            self.id = id
            self.services = services
            self.families = families.map(\.rawValue)
            self.requiresName = requiresName
        }
    }

    private static let profiles: [Profile] = [
        .init("shearwater", [ShearwaterBLE.serviceUUID.uuidString], [DC_FAMILY_SHEARWATER_PETREL]),
        .init(
            "hw", ["FEFB", "2456E1B9-26E2-8F83-E744-F34F01E9D701"],
            [DC_FAMILY_HW_OSTC, DC_FAMILY_HW_FROG, DC_FAMILY_HW_OSTC3]),
        .init("mares", ["544E326B-5B72-C6B0-1C46-41C1BC448118"], [DC_FAMILY_MARES_ICONHD]),
        .init("cressi", ["6E400001-B5A3-F393-E0A9-E50E24DC10B8"], [DC_FAMILY_CRESSI_GOA]),
        .init("suunto-eon", ["98AE7120-E62E-11E3-BADD-0002A5D5C51B"], [DC_FAMILY_SUUNTO_EONSTEEL]),
        .init("pelagic", ["CB3C4555-D670-4670-BC20-B61DBC851E9A"], [DC_FAMILY_OCEANIC_ATOM2]),
        .init("pelagic-i330r", ["CA7B0001-F785-4C38-B599-C7C5FBADB034"], [DC_FAMILY_PELAGIC_I330R]),
        .init("scubapro", ["FDCDEAAA-295D-470E-BF15-04217B7AA0A0"], [DC_FAMILY_UWATEC_SMART]),
        // FCEF is also advertised by DNA oxygen analyzers.
        .init("divesoft", ["FCEF"], [DC_FAMILY_DIVESOFT_FREEDOM], requiresName: true),
        .init("halcyon", ["00000001-8C3B-4F2C-A59E-8C08224F3253"], [DC_FAMILY_HALCYON_SYMBIOS]),
        .init("seac", ["84968FFE-D26D-478A-B953-5010BCF58BCA"], [DC_FAMILY_SEAC_SCREEN]),
        .init("shearwater-perdix3", ["1AA44039-1667-4B29-87CC-DFECAAF31D97"], [DC_FAMILY_SHEARWATER_PETREL]),
        .init("suunto-nautic", ["61353090-8231-49CC-B57A-886370740041"], []),
        .init("nordic-uart", ["6E400001-B5A3-F393-E0A9-E50E24DCCA9E"], [], requiresName: true),
    ]

    public static let excludedServiceUUIDStrings = [
        "00001530-1212-EFDE-1523-785FEABCD123",
        "9E5D1E47-5C13-43A0-8635-82AD38A1386F",
        "A86ABC2D-D44C-442E-99F7-80059A873E36",
    ]
    public static var serviceUUIDStrings: [String] { profiles.flatMap(\.services).compactMap(normalizeUUID) }
    #if canImport(CoreBluetooth)
        public static var serviceUUIDs: [CBUUID] { serviceUUIDStrings.map { CBUUID(string: $0) } }
    #endif

    public static func normalizeUUID(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let expanded: String
        if text.count == 4 {
            expanded = "0000\(text)-0000-1000-8000-00805F9B34FB"
        } else if text.count == 8 {
            expanded = "\(text)-0000-1000-8000-00805F9B34FB"
        } else {
            expanded = text
        }
        return UUID(uuidString: expanded)?.uuidString
    }

    public static func identify(advertisement: DiveComputerAdvertisement) throws -> DiveComputerIdentification
    {
        let services = Set(
            (advertisement.serviceUUIDs + Array(advertisement.serviceData.keys)).compactMap(normalizeUUID))
        var matched = profiles.filter { !services.isDisjoint(with: $0.services.compactMap(normalizeUUID)) }
        // Vendor-specific framing takes precedence over generic UART.
        if matched.contains(where: { $0.id != "nordic-uart" }) {
            matched.removeAll { $0.id == "nordic-uart" }
        }
        guard !matched.isEmpty else {
            return .init(state: .unrecognized, profileIDs: [], candidates: [], openingDescriptor: nil)
        }
        // A shared service is not sufficient evidence. Never hand DNA to a C driver.
        if services.contains("0BCB0001-0BE0-4C5A-8F2B-CCB9E8CDBB1F") {
            matched.removeAll { $0.id == "divesoft" }
        }
        let catalog = try DiveComputerDescriptor.all().filter(\.supportsBLE)
        let name = advertisement.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [DiveComputerDescriptor] = []
        var retained: [Profile] = []
        var requiresShearwaterOverride = false
        for profile in matched {
            let familyCandidates = catalog.filter {
                guard profile.families.contains($0.family) else { return false }
                // Perdix 3 selects upstream's V2 framing and uses a different
                // BLE service. Never offer it as an override on the V1 profile.
                if profile.id == "shearwater" { return $0.product != "Perdix 3" }
                if profile.id == "shearwater-perdix3" { return $0.product == "Perdix 3" }
                return true
            }
            var possible = familyCandidates
            if let name, !name.isEmpty {
                possible = try possible.filter { try $0.matchesBLEName(name) }
                if profile.id == "shearwater", possible.isEmpty, !familyCandidates.isEmpty {
                    // A renamed device may still expose the distinct Shearwater
                    // service. Keep explicit, validated overrides available, but
                    // do not automatically infer its driver from an unknown name.
                    possible = familyCandidates
                    requiresShearwaterOverride = true
                }
                if profile.requiresName && possible.isEmpty && profile.id != "nordic-uart" { continue }
            } else if profile.requiresName {
                possible = []
            }
            retained.append(profile)
            candidates.append(contentsOf: possible)
        }
        let ids = retained.map(\.id)
        let unique = Array(Set(candidates)).sorted { ($0.vendor, $0.product) < ($1.vendor, $1.product) }
        guard !ids.isEmpty else {
            return .init(state: .unrecognized, profileIDs: [], candidates: [], openingDescriptor: nil)
        }
        if ids.count != 1 || (retained[0].requiresName && unique.isEmpty) {
            return .init(state: .ambiguous, profileIDs: ids, candidates: unique, openingDescriptor: nil)
        }
        if ids == ["shearwater"], !unique.isEmpty {
            if requiresShearwaterOverride {
                return .init(state: .ambiguous, profileIDs: ids, candidates: unique, openingDescriptor: nil)
            }
            // These descriptors share V1 framing. The C driver obtains the actual
            // model during foreach; dc_parser_new uses that device information.
            // Prefer an exact label for diagnostics, otherwise use its baseline.
            let exact = unique.first { $0.product.caseInsensitiveCompare(name ?? "") == .orderedSame }
            let baseline = unique.first { $0.product == "Petrel 2" }
            return .init(
                state: .supported, profileIDs: ids, candidates: unique, openingDescriptor: exact ?? baseline)
        }
        return .init(state: .unsupported, profileIDs: ids, candidates: unique, openingDescriptor: nil)
    }

    public static func discovery(advertisement: DiveComputerAdvertisement, isDummy: Bool = false) throws
        -> DiveComputerDiscovery
    {
        .init(
            advertisement: advertisement, identification: try identify(advertisement: advertisement),
            isDummy: isDummy)
    }
}

extension DiveComputerDescriptor {
    func matchesBLEName(_ name: String) throws -> Bool {
        try withPointer { pointer in
            name.withCString { dc_descriptor_filter(pointer, DC_TRANSPORT_BLE, $0) != 0 }
        }
    }
}
