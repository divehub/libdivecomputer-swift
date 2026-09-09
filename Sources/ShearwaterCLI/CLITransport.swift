import Foundation
import LibDiveComputer

@MainActor
protocol CLITransport: AnyObject {
    func scan(timeout: TimeInterval) async throws -> [DiveComputerDiscovery]
    func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor?) async throws
        -> any DiveComputerSessionProviding
    func disconnect()
}

@MainActor
final class CLIDummyTransport: CLITransport {
    private let configuration = DummyDiveComputerConfiguration()
    private let session = DummyDiveComputerSession()
    func scan(timeout: TimeInterval) async throws -> [DiveComputerDiscovery] {
        try Task.checkCancellation()
        return [try configuration.discovery()]
    }
    func connect(_ discovery: DiveComputerDiscovery, descriptor: DiveComputerDescriptor?) async throws
        -> any DiveComputerSessionProviding
    {
        guard discovery.isDummy, discovery.id == configuration.id else {
            throw DiveComputerError("Unknown dummy device")
        }
        if let descriptor, descriptor.product != "Teric" {
            throw DiveComputerError("Bundled dummy uses Teric")
        }
        try await session.attach(configuration: configuration)
        return session
    }
    func disconnect() { session.detach() }
}
