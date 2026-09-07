import Testing
import Foundation
@testable import UpLinkKit

// SYMPTOM: the bridge carries traffic normally for tens of minutes of browsing
// and then the session ends for no visible reason, reconnects, and works again.
//
// When the DESTINATION closes first — any server-initiated close, an ended
// keep-alive, a `Connection: close` response — the phone wrote a CLOSE frame
// and tore down its pipes, but never removed the stream from its own
// `Multiplexer`. `failStream` does exactly that removal; this path did not.
//
// The Mac's reciprocal close then throws `unknownStream` and returns early, so
// no CLOSE ever comes back to release it either. Every server-closed stream
// leaks one slot, permanently, for the life of the session.
//
// At `maxConcurrentStreams` the next OPEN throws `streamLimitReached`, which
// propagates out of the responder's run loop and ends the session. A busy page
// opens dozens of connections and servers close most idle ones, so the limit is
// reachable in well under an hour of ordinary use.

@Suite("Regression: a destination closing first must not leak a slot")
struct ResponderStreamLeakRegressionTests {

    /// Sends one chunk and then closes, which is what a server ending a
    /// connection looks like from this side.
    private actor ClosingDestination: DestinationConnection {
        private var pending: [Data]
        private var closed = false
        init(response: [Data]) { pending = response }

        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? {
            guard !pending.isEmpty else { closed = true; return nil }
            return pending.removeFirst()
        }
        func close() async { closed = true }
        func egressInterface() async -> EgressInterface { .cellular }
    }

    private actor ClosingDialer: DestinationDialer {
        func connect(to destination: StreamOpen) async throws -> DestinationConnection {
            ClosingDestination(response: [Data("hi".utf8)])
        }
    }

    @Test("The responder releases the slot when the destination closes first")
    func slotIsReleased() async throws {
        let (macSide, phoneSide) = await InMemoryFrameChannel.makePair()
        let initiator = BridgeInitiator(channel: macSide)
        let responder = BridgeResponder(channel: phoneSide, dialer: ClosingDialer())

        let tasks = [
            Task { do { try await responder.run() } catch {} },
            Task { do { try await initiator.run() } catch {} },
        ]
        defer { tasks.forEach { $0.cancel() } }

        let stream = try await initiator.openStream(
            to: StreamOpen(proto: .tcp, host: "example.com", port: 443))
        // Drain until the destination closes, which is what triggers the path.
        while await stream.receive() != nil {}

        // Give the close a moment to travel and be applied on both sides.
        for _ in 0 ..< 50 {
            if await responder.retainedStreamStateCount == 0 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(await responder.retainedStreamStateCount == 0)
    }

    // The leak is per-stream and permanent, so what actually kills a session is
    // accumulation. One stream proves the mechanism; several prove it does not
    // merely lag.
    @Test("Slots do not accumulate across many server-closed streams")
    func slotsDoNotAccumulate() async throws {
        let (macSide, phoneSide) = await InMemoryFrameChannel.makePair()
        let initiator = BridgeInitiator(channel: macSide)
        let responder = BridgeResponder(channel: phoneSide, dialer: ClosingDialer())

        let tasks = [
            Task { do { try await responder.run() } catch {} },
            Task { do { try await initiator.run() } catch {} },
        ]
        defer { tasks.forEach { $0.cancel() } }

        for _ in 0 ..< 25 {
            let stream = try await initiator.openStream(
                to: StreamOpen(proto: .tcp, host: "example.com", port: 443))
            while await stream.receive() != nil {}
        }

        for _ in 0 ..< 100 {
            if await responder.retainedStreamStateCount == 0 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(await responder.retainedStreamStateCount == 0)
    }
}
