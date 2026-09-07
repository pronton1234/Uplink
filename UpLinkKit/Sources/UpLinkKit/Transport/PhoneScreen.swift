import Foundation

/// How far a start has got.
///
/// In the kit rather than the app because the screen is resolved here, and a
/// step the resolver cannot see is a step the screen can contradict.
public enum PhoneStartStep: Equatable, Sendable {
    /// Nothing in flight.
    case idle
    /// Asking the Mac to raise its access point.
    case askingMac
    /// Joining the network the Mac hosts.
    case joiningNetwork
    /// Bringing the tunnel up.
    case startingTunnel

    public var isBusy: Bool { self != .idle }
}

/// Everything the phone's one screen says, decided in one place.
///
/// **Because three views were each deciding for themselves, and disagreed.**
/// Photographed 11:23: the dial read "Ready", the line under it read "Not
/// bridging — start the UpLink network from your Mac's menu bar", the button
/// read "Connecting…" with a spinner, and a banner between them warned that
/// nothing had answered. Four statements, three of them wrong, one of them
/// instructions for a product that no longer works that way — all on screen at
/// once, because the dial keyed off `state`, the button keyed off `startStep`,
/// and the banner keyed off both plus the last control outcome.
///
/// A screen assembled from independent opinions will eventually hold two of
/// them. The fix is not better copy in three places; it is one place.
public struct PhoneScreen: Equatable, Sendable {

    /// Inside the dial.
    public let headline: String
    public let symbol: String
    public let tone: Tone
    /// Immediately under the dial.
    public let title: String
    /// The explanation, if there is anything worth saying.
    public let detail: String?
    /// The buttons, in the order they should appear. The first is the primary.
    public let controls: [PhoneControl]

    public enum Tone: Sendable, Equatable {
        case idle
        /// Something is happening and the user is waiting on it.
        case working
        /// Bridging over cellular: what they turned it on for.
        case good
        /// Bridging, but not over cellular — so nothing is being bypassed.
        case warning
        case bad
    }
}

public enum PhoneScreenResolver {

    /// - Parameters:
    ///   - condition: what the bridge is doing.
    ///   - egress: how traffic is actually leaving, once anything has.
    ///   - peer: the Mac on the other end, once there is one.
    ///   - step: how far a start has got.
    ///   - reach: what became of the last request to the Mac.
    ///   - unanswered: consecutive attempts that did not reach the Mac. Used to
    ///     hold back the alarming explanation until it has earned its place —
    ///     the first attempt not answering is ordinary, and telling someone to
    ///     go and check a privacy setting while the join is still running is
    ///     both wrong and frightening.
    ///   - cableAttached: whether this phone appears to be plugged in.
    public static func screen(
        condition: PhoneBridgeCondition,
        egress: EgressInterface? = nil,
        peer: String? = nil,
        step: PhoneStartStep = .idle,
        reach: ControlOutcome? = nil,
        unanswered: Int = 0,
        cableAttached: Bool = false
    ) -> PhoneScreen {

        // A LIVE BRIDGE OUTRANKS EVERYTHING. A step still finishing underneath
        // one is bookkeeping, not news.
        if condition == .bridging {
            return bridging(egress: egress ?? .unknown, peer: peer)
        }

        if condition == .needsPermission {
            return PhoneScreen(
                headline: "Setup",
                symbol: "lock.shield",
                tone: .idle,
                title: "One-time setup needed",
                detail: "iOS needs your permission to add a VPN configuration. UpLink uses it to keep running while your phone is locked — it does not send your traffic to a server.",
                controls: [.turnOn]
            )
        }

        // A START IN PROGRESS IS THE MOST IMPORTANT THING ON THE SCREEN, and it
        // was the one thing the dial never showed. It read "Ready" for the
        // fifty seconds a start can take.
        if step.isBusy {
            return starting(step: step, reach: reach, cableAttached: cableAttached)
        }

        switch condition {
        case .failed:
            return PhoneScreen(
                headline: "Problem",
                symbol: "exclamationmark.triangle",
                tone: .bad,
                title: "Couldn't bridge",
                detail: cableAttached ? cableAdvice : nil,
                controls: [.tryAgain]
            )

        case .listening:
            return waiting(reach: reach, unanswered: unanswered, cableAttached: cableAttached)

        case .off:
            return PhoneScreen(
                headline: "Ready",
                symbol: "personalhotspot",
                tone: .idle,
                title: "Not bridging",
                // NOT "start the UpLink network from your Mac's menu bar".
                // That sentence outlived the product it described: the phone
                // drives everything now, and sending someone to the Mac is the
                // exact friction this exists to remove.
                detail: cableAttached
                    ? cableAdvice
                    : "Tap Turn On. Your Mac starts its network by itself — you don't need to touch it.",
                controls: [.turnOn]
            )

        case .bridging, .needsPermission:
            // Both handled above; unreachable.
            return PhoneScreen(
                headline: "Ready", symbol: "personalhotspot", tone: .idle,
                title: "Not bridging", detail: nil, controls: [.turnOn]
            )
        }
    }

    // MARK: -

    /// Worded conditionally on purpose. All the phone can actually observe is
    /// that it is charging, which a wall plug does too — so the sentence has to
    /// read correctly when the guess is wrong.
    private static let cableAdvice =
        "If this phone is plugged into your Mac, unplug it. UpLink bridges over Wi-Fi, and a cable gives the two a second path that gets in the way."

    private static func starting(
        step: PhoneStartStep, reach: ControlOutcome?, cableAttached: Bool
    ) -> PhoneScreen {
        let detail: String? = switch step {
        case .askingMac:
            "Asking your Mac to start its network."
        case .joiningNetwork:
            switch reach {
            case .delivered:
                "Your Mac got the request. Joining its network."
            case .noSharedNetwork, .none:
                "This phone isn't on any Wi-Fi. Joining in case your Mac is already hosting."
            case .noAnswer:
                "Your Mac hasn't answered yet. Joining its network in case it's already hosting."
            }
        case .startingTunnel:
            "Starting the bridge."
        case .idle:
            nil
        }

        return PhoneScreen(
            headline: "Starting",
            symbol: "arrow.triangle.2.circlepath",
            tone: .working,
            title: "Connecting to your Mac",
            detail: cableAttached ? [detail, cableAdvice].compactMap { $0 }.joined(separator: " ") : detail,
            // Turn Off only. Offering to start something that is starting is
            // how three overlapping attempts got going in the first place.
            controls: [.turnOff]
        )
    }

    private static func waiting(
        reach: ControlOutcome?, unanswered: Int, cableAttached: Bool
    ) -> PhoneScreen {
        let detail: String
        var controls: [PhoneControl] = [.tryAgain, .turnOff]
        if cableAttached {
            detail = cableAdvice
        } else if unanswered >= unansweredBeforeAdvice, reach == .noAnswer {
            detail = "Your Mac isn't answering on this Wi-Fi. Check UpLink is running on it, and that Settings › UpLink › Local Network is on."
        } else if reach == .noSharedNetwork {
            // NAMES THE RADIO, NOT THE NETWORK, and the distinction is the
            // whole point of the peer-to-peer route.
            //
            // Being on no network is fine now: the Mac can be reached directly
            // over AWDL. What cannot be worked around is the Wi-Fi *switch*
            // being off, because that link needs the radio — and so does
            // joining the network the Mac raises, so a phone with the radio off
            // could never have bridged anyway. That makes it the one thing
            // worth asking the user for, and the earlier wording asked for the
            // wrong thing.
            detail = "This phone isn't on any Wi-Fi. It doesn't need to be joined to a network — but the Wi-Fi switch has to be on, because that's how it joins your Mac's network to carry the traffic."
            controls = [.openWiFiSettings, .tryAgain, .turnOff]
        } else {
            detail = "Your Mac has been asked to start its network, and this keeps asking until it does. You can lock your phone."
        }

        return PhoneScreen(
            headline: "Waiting",
            symbol: "wifi",
            tone: .working,
            title: "Waiting for your Mac",
            detail: detail,
            // TRY AGAIN, and this is the gap it fills. The only control here
            // used to be Turn Off — which sends the Mac the opposite command —
            // so someone whose first attempt had missed had no way to ask
            // again except to switch the whole thing off and on.
            controls: controls
        )
    }

    /// How many unanswered attempts before naming Local Network permission.
    ///
    /// More than one, because a single attempt not answering is ordinary — the
    /// Mac may simply not be hosting yet — and sending someone to a privacy
    /// setting over it is a false alarm they cannot unsee.
    public static let unansweredBeforeAdvice = 2

    private static func bridging(egress: EgressInterface, peer: String?) -> PhoneScreen {
        let named = peer ?? "your Mac"
        switch egress {
        case .cellular:
            return PhoneScreen(
                headline: "Cellular",
                symbol: "antenna.radiowaves.left.and.right",
                tone: .good,
                title: "Bridging \(named)",
                detail: "Your Mac's traffic is going out over cellular. You can lock your phone.",
                controls: [.turnOff]
            )
        case .unknown:
            // Nothing has been dialled yet, so nothing is known. That is not a
            // fault and must not be drawn as one.
            return PhoneScreen(
                headline: "Connected",
                symbol: "antenna.radiowaves.left.and.right",
                tone: .good,
                title: "Connected to \(named)",
                detail: "Waiting for your Mac to send something. The route is only reported once real traffic goes out.",
                controls: [.turnOff]
            )
        default:
            return PhoneScreen(
                headline: egress.displayName,
                symbol: "exclamationmark.triangle",
                tone: .warning,
                title: "Bridging \(named) over \(egress.displayName)",
                detail: "Traffic is not going over cellular, so you're not bypassing anything. Check that cellular data is on.",
                controls: [.turnOff]
            )
        }
    }
}
