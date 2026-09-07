import Testing
@testable import UpLinkKit

/// Observed 01:10:17–01:10:57: the Mac raised its access point at the phone's
/// request, dialled the address in a DHCP lease written an hour earlier, timed
/// out three times because the phone had not associated yet, and announced that
/// the phone's half of the pairing was gone. Nothing was wrong with the
/// pairing; the phone was still joining.
@Suite("Regression: only a refusal counts as a refusal")
struct HandshakeRefusalRegressionTests {

    /// The one error that means giving up is correct: the peer answered, and
    /// said no. Retrying cannot fix a key the other side no longer holds.
    @Test("a rejected handshake is a refusal")
    func rejectionCounts() {
        #expect(ChannelError.handshakeFailed("TLS rejected").meansPeerRefusedUs)
    }

    /// The rule this encodes: **nobody answering is not somebody refusing.**
    @Test("a timeout is not a refusal, however it is worded")
    func timeoutDoesNotCount() {
        #expect(!ChannelError.timedOut("no connection within 12s").meansPeerRefusedUs)
        #expect(!ChannelError.timedOut("write not acknowledged within 10s").meansPeerRefusedUs)
        #expect(!ChannelError.timedOut("destination did not answer within 12s").meansPeerRefusedUs)
    }

    @Test("nor is anything else transient")
    func transientDoesNotCount() {
        #expect(!ChannelError.connectionRefused.meansPeerRefusedUs)
        #expect(!ChannelError.notConnected.meansPeerRefusedUs)
        #expect(!ChannelError.peerClosed.meansPeerRefusedUs)
        #expect(!ChannelError.versionMismatch(2).meansPeerRefusedUs)
    }

    /// A timeout and a refusal must not compare equal, or the split is only
    /// skin deep.
    @Test("a timeout and a refusal are different errors")
    func distinctCases() {
        #expect(ChannelError.timedOut("x") != ChannelError.handshakeFailed("x"))
    }
}
