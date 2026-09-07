import Testing
import Foundation
@testable import UpLinkKit

// SYMPTOM, reported 2026-08-22: a laptop closed and left somewhere with working
// internet began sharing anyway and stayed that way.
//
// The decision to host lived in AppDelegate, which the SwiftPM test bundle
// cannot import, so none of the 418 tests could reach it. It was fixed by
// requiring sustained absence — and that fix had no test either. These are that
// test, against the extracted policy.
//
// The decision destroys the evidence for its own trigger: hosting takes the
// Wi-Fi radio, so from that instant the Mac cannot see its own network and the
// check can never disagree with itself. One wrong reading latches it on
// permanently, which is why the span below is the requirement, not a tuning
// knob.

@Suite("Regression: hosting waits for the network to be gone, not merely unseen")
struct SelfHostPolicyRegressionTests {

    /// No wake recently, no raise recently — the ordinary case.
    private func decide(
        streak: Int,
        hasOwnNetwork: Bool,
        hostedNetworkUp: Bool = false,
        sessionLive: Bool = false,
        secondsSinceWake: TimeInterval = 3600,
        secondsSinceLastRaise: TimeInterval? = nil
    ) -> SelfHostPolicy.Decision {
        SelfHostPolicy.decide(
            streak: streak,
            hasOwnNetwork: hasOwnNetwork,
            hostedNetworkUp: hostedNetworkUp,
            sessionLive: sessionLive,
            secondsSinceWake: secondsSinceWake,
            secondsSinceLastRaise: secondsSinceLastRaise
        )
    }

    // THE DEFECT ITSELF. One negative reading must never be enough.
    @Test("A single reading of 'no network' never hosts")
    func singleReadingNeverHosts() {
        #expect(decide(streak: 0, hasOwnNetwork: false) == .wait(streak: 1))
    }

    @Test("Sustained absence hosts, and only on the last check")
    func sustainedAbsenceHosts() {
        #expect(decide(streak: 1, hasOwnNetwork: false) == .wait(streak: 2))
        #expect(decide(streak: 2, hasOwnNetwork: false) == .host)
    }

    // A network that comes back mid-streak must throw the count away, or a
    // flapping link accumulates its way to a takeover it never earned.
    @Test("A network reappearing resets the streak")
    func networkReappearingResets() {
        #expect(decide(streak: 2, hasOwnNetwork: true) == .reset)
    }

    // The owner's hard rule, and it must not be reachable by any streak length.
    @Test("Hosting is refused while the Mac has a network, at any streak")
    func neverHostsWithANetwork() {
        for streak in 0 ... 50 {
            #expect(decide(streak: streak, hasOwnNetwork: true) == .reset)
        }
    }

    // THE REQUIREMENT, AS AN ASSERTION. If someone later "simplifies" the count
    // to 1 or drops the interval to a second, this fails — which is the point.
    // The span is what rejects a transient; the count and interval are only how
    // it is spelled.
    @Test("The sustained window is at least twenty seconds")
    func windowIsLongEnoughToRejectATransient() {
        let span = Double(SelfHostPolicy.checksBeforeHosting - 1) * SelfHostPolicy.checkInterval
        #expect(span >= 20)
    }

    @Test("And it still reaches the thirty-second target")
    func windowIsShortEnoughToBeUseful() {
        let worstCase = Double(SelfHostPolicy.checksBeforeHosting) * SelfHostPolicy.checkInterval
        #expect(worstCase <= 30)
    }

    // Closing a lid is a wake-adjacent event, and waking is when an interface
    // is most likely to read as absent while coming back.
    @Test("Hosting is refused inside the wake grace, and the streak is dropped")
    func wakeGraceHolds() {
        #expect(decide(streak: 2, hasOwnNetwork: false, secondsSinceWake: 5) == .reset)
    }

    @Test("Past the wake grace it behaves normally again")
    func wakeGraceExpires() {
        let past = SelfHostPolicy.wakeGrace + 1
        #expect(decide(streak: 2, hasOwnNetwork: false, secondsSinceWake: past) == .host)
    }

    // Raising is not idempotent: each one re-applies the sharing configuration
    // and macOS rebuilds the access point, dropping every client. Two raises
    // seconds apart have already torn one down mid-startup.
    @Test("A recent raise blocks another, without losing the streak")
    func recentRaiseBlocksHosting() {
        #expect(decide(streak: 2, hasOwnNetwork: false, secondsSinceLastRaise: 5) == .wait(streak: 2))
    }

    @Test("Once the cooldown passes, hosting proceeds")
    func cooldownExpires() {
        let past = SelfHostPolicy.raiseCooldown + 1
        #expect(decide(streak: 2, hasOwnNetwork: false, secondsSinceLastRaise: past) == .host)
    }

    // Carried into the extracted type so the move cannot silently drop them.
    // Both were guards in the original AppDelegate implementation.
    @Test("The original guards survived the extraction")
    func originalGuardsIntact() {
        #expect(decide(streak: 2, hasOwnNetwork: false, hostedNetworkUp: true) == .reset)
        #expect(decide(streak: 2, hasOwnNetwork: false, sessionLive: true) == .reset)
    }
}
