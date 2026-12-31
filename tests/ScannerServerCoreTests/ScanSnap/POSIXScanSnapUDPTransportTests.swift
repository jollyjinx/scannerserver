import Testing
@testable import ScannerServerCore

struct POSIXScanSnapUDPTransportTests {
    @Test("UDP readiness returns each datagram with its sender")
    func readsDatagrams() async throws {
        let receiver = try POSIXScanSnapUDPTransport()
        let sender = try POSIXScanSnapUDPTransport()
        let senderPort = try await sender.bind(to: .anyIPv4(port: 0), allowsBroadcast: false)
        let port = try await receiver.bind(to: .anyIPv4(port: 0), allowsBroadcast: false)
        let endpoint = ScanSnapSocketAddress(host: "127.0.0.1", port: port)

        async let first = receiver.receive(maximumBytes: 64, timeoutMilliseconds: 2_000)
        try await sender.send([1, 2, 3], to: endpoint)
        try await sender.send([4, 5], to: endpoint)
        let packet = try #require(try await first)
        #expect(packet.bytes == [1, 2, 3])
        #expect(packet.remoteAddress == ScanSnapSocketAddress(host: "127.0.0.1", port: senderPort))
        #expect(try await receiver.receive(maximumBytes: 64, timeoutMilliseconds: 0)?.bytes == [4, 5])
        await receiver.close()
        await sender.close()
    }

    @Test("UDP receive times out and can be cancelled or closed")
    func receiveTermination() async throws {
        let receiver = try POSIXScanSnapUDPTransport()
        _ = try await receiver.bind(to: .anyIPv4(port: 0), allowsBroadcast: false)
        #expect(try await receiver.receive(maximumBytes: 64, timeoutMilliseconds: 30) == nil)

        let cancelled = Task { try await receiver.receive(maximumBytes: 64, timeoutMilliseconds: .max) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }

        let closing = Task { try await receiver.receive(maximumBytes: 64, timeoutMilliseconds: 2_000) }
        try await Task.sleep(for: .milliseconds(30))
        await receiver.close()
        await #expect(throws: CancellationError.self) { _ = try await closing.value }
    }
}
