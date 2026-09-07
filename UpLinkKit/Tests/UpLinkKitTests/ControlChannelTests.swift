import Testing
import Foundation
@testable import UpLinkKit

@Suite("The control channel carries commands and nothing else")
struct ControlChannelTests {

    @Test("Every command round-trips")
    func roundTrips() {
        for command in ControlCommand.allCases {
            #expect(ControlCommand.decode(command.encoded) == command)
        }
    }

    @Test("A command is exactly one byte")
    func oneByte() {
        for command in ControlCommand.allCases {
            #expect(command.encoded.count == 1)
        }
    }

    // THE GUARANTEE, AS A TEST. The moment a longer write is accepted this
    // stops being a control channel and starts being somewhere traffic can go.
    @Test("Anything longer than one byte is refused")
    func refusesPayloads() {
        #expect(ControlCommand.decode(Data([0x01, 0x01])) == nil)
        #expect(ControlCommand.decode(Data(repeating: 0x01, count: 512)) == nil)
        #expect(ControlCommand.decode(Data()) == nil)
    }

    @Test("An unknown byte is refused rather than guessed at")
    func refusesUnknown() {
        #expect(ControlCommand.decode(Data([0x00])) == nil)
        #expect(ControlCommand.decode(Data([0xFF])) == nil)
    }

    // Raise and lower are opposites travelling the same one-byte channel, so a
    // collision between them would not fail — it would silently do the wrong
    // one, which is far worse than not working.
    @Test("Every command has a distinct byte")
    func commandsAreDistinct() {
        let bytes = ControlCommand.allCases.map(\.rawValue)
        #expect(Set(bytes).count == bytes.count)
    }

    // Two services pointing in opposite directions must not share a type, or a
    // device can discover and answer itself.
    @Test("The control service is distinct from the session service")
    func serviceTypesAreDistinct() {
        #expect(ControlChannel.serviceType != UpLinkIdentifiers.bonjourServiceType)
    }
}
