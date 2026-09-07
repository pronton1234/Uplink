import Foundation

/// Decides whether the Mac should start hosting its access point unasked.
///
/// **This lives in the kit because it could not be tested where it was.** The
/// decision was written inline in `AppDelegate`, which the SwiftPM test bundle
/// cannot import, so none of the suite could reach it — including the fix for a
/// laptop that closed in a place with working internet and began sharing
/// anyway. That fix shipped with no test, which is the shape this repository
/// has recorded costing it the most.
///
/// **Why sustained absence, rather than a single reading.** Hosting takes the
/// Wi-Fi radio, so from the instant it starts the Mac cannot see its own
/// network any more and this check can never disagree with itself afterwards.
/// One wrong reading therefore latches hosting on permanently, and a lid
/// closing is exactly the event that produces one. The span of consecutive
/// negatives is the requirement; the interval and the count are only how it is
/// spelled, which is why a test asserts the span rather than the constants.
public enum SelfHostPolicy {

    /// How often the caller should ask.
    public static let checkInterval: TimeInterval = 10
    /// Consecutive negative readings before hosting.
    ///
    /// Three samples ten seconds apart span twenty seconds and decide within
    /// thirty — far longer than the momentary drop that caused the defect, and
    /// six times sooner than the three minutes it replaced. Sampling finely is
    /// *safer* for a fixed span, not less safe: every extra sample is another
    /// chance for a returning network to reset the count.
    public static let checksBeforeHosting = 3
    /// How long after waking to distrust the interface list entirely.
    ///
    /// Waking is when an interface is most likely to read as absent while it is
    /// on its way back, and the reported failure was a closing lid.
    public static let wakeGrace: TimeInterval = 30
    /// How long after a raise before another may be attempted.
    ///
    /// Raising is **not idempotent**: it re-applies the sharing configuration
    /// and macOS rebuilds the access point from scratch, dropping every client.
    /// Two raises four seconds apart have already torn one down mid-startup.
    public static let raiseCooldown: TimeInterval = 45

    /// How long an explicit Stop suppresses automatic hosting.
    ///
    /// **Bounded, because "off" and "off forever" are different requests.** The
    /// flag used to last for the life of the process, which is right at a desk
    /// and a trap in a car: the phone can only reach a Mac that is already
    /// hosting, so a Mac that has been told to stop and will never host again
    /// on its own cannot be restarted by the phone at all. Ten minutes is long
    /// enough to mean "I am done for now" and short enough that the Mac is
    /// useful again by the time anyone wants it.
    public static let stopHonouredFor: TimeInterval = 600

    /// Whether a Stop at `stoppedAt` still suppresses automatic hosting.
    public static func stopStillHonoured(stoppedAt: Date?, now: Date = Date()) -> Bool {
        guard let stoppedAt else { return false }
        return now.timeIntervalSince(stoppedAt) < stopHonouredFor
    }

    public enum Decision: Equatable, Sendable {
        /// Start hosting now.
        case host
        /// Not yet — carry this streak forward.
        case wait(streak: Int)
        /// Nothing to do, and forget any streak.
        case reset
    }

    /// - Parameters:
    ///   - streak: consecutive negative readings so far.
    ///   - hasOwnNetwork: does the Mac have a network of its own to lose?
    ///   - hostedNetworkUp: is the access point already up?
    ///   - sessionLive: is a bridge already carrying traffic?
    ///   - secondsSinceWake: since the machine last woke.
    ///   - secondsSinceLastRaise: since the last raise, or nil if never.
    public static func decide(
        streak: Int,
        hasOwnNetwork: Bool,
        hostedNetworkUp: Bool,
        sessionLive: Bool,
        secondsSinceWake: TimeInterval,
        secondsSinceLastRaise: TimeInterval?
    ) -> Decision {
        // Already hosting, or already bridging: there is nothing to decide, and
        // a streak carried across either would be measuring the wrong thing.
        if hostedNetworkUp || sessionLive { return .reset }

        // The rule that must never be reachable by any streak length: a Mac
        // with a working network of its own is never taken over.
        if hasOwnNetwork { return .reset }

        // Distrust the reading entirely near a wake, rather than counting it.
        if secondsSinceWake < wakeGrace { return .reset }

        let next = streak + 1
        guard next >= checksBeforeHosting else { return .wait(streak: next) }

        // The absence is established. Hold the streak rather than advancing it,
        // so the cooldown delays hosting without losing what has been observed.
        if let sinceRaise = secondsSinceLastRaise, sinceRaise < raiseCooldown {
            return .wait(streak: streak)
        }
        return .host
    }
}
