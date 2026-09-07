import Testing
@testable import UpLinkKit

/// Photographed 11:23, all on screen at once: the dial read "Ready", the line
/// under it read "Not bridging — start the UpLink network from your Mac's menu
/// bar", the button read "Connecting…" with a spinner, and a banner between
/// them warned that nothing had answered. Four statements, three wrong.
///
/// The dial keyed off `state`, the button off `startStep`, and the banner off
/// both. A screen assembled from independent opinions will eventually hold two
/// of them, so these tests are about the screen as a whole, never one line.
@Suite("Regression: the screen cannot contradict itself")
struct PhoneScreenRegressionTests {

    /// The exact photographed contradiction.
    @Test("a start in progress is never drawn as Ready")
    func startingIsNeverReady() {
        for step in [PhoneStartStep.askingMac, .joiningNetwork, .startingTunnel] {
            let screen = PhoneScreenResolver.screen(condition: .off, step: step)
            #expect(screen.headline != "Ready")
            #expect(screen.title != "Not bridging")
            #expect(screen.tone == .working)
        }
    }

    /// The sentence that outlived the product it described. The phone drives
    /// everything; sending the user to the Mac is the friction this exists to
    /// remove.
    @Test("nothing ever tells the user to go to the Mac's menu bar")
    func neverSendsTheUserToTheMac() {
        let conditions: [PhoneBridgeCondition] = [.off, .listening, .bridging, .failed, .needsPermission]
        let steps: [PhoneStartStep] = [.idle, .askingMac, .joiningNetwork, .startingTunnel]
        for condition in conditions {
            for step in steps {
                for cable in [true, false] {
                    let screen = PhoneScreenResolver.screen(
                        condition: condition, step: step, cableAttached: cable
                    )
                    let words = [screen.headline, screen.title, screen.detail ?? ""].joined(separator: " ")
                    #expect(!words.lowercased().contains("menu bar"))
                }
            }
        }
    }

    /// Waiting used to offer Turn Off and nothing else — which sends the Mac
    /// the OPPOSITE command. Someone whose first attempt missed had no way to
    /// ask again except to switch the whole thing off and on.
    @Test("waiting offers a way to ask again, not only a way to stop")
    func waitingCanRetry() {
        let screen = PhoneScreenResolver.screen(condition: .listening)
        #expect(screen.controls.contains(.tryAgain))
        #expect(screen.controls.contains(.turnOff))
        #expect(screen.controls.first == .tryAgain)
    }

    /// Offering to start something that is already starting is how three
    /// overlapping attempts got going, each with its own join loop.
    @Test("a start in progress never offers to start again")
    func startingNeverOffersToStart() {
        for step in [PhoneStartStep.askingMac, .joiningNetwork, .startingTunnel] {
            let screen = PhoneScreenResolver.screen(condition: .off, step: step)
            #expect(!screen.controls.contains { $0.switchesOn })
        }
    }

    /// A live bridge outranks a step still finishing underneath it.
    @Test("a live bridge is never described as connecting")
    func bridgingOutranksTheStep() {
        let screen = PhoneScreenResolver.screen(
            condition: .bridging, egress: .cellular, peer: "Air", step: .joiningNetwork
        )
        #expect(screen.headline == "Cellular")
        #expect(screen.tone == .good)
        #expect(screen.detail?.contains("Joining") != true)
    }

    /// Told to check a privacy setting while the join was still running. A
    /// first attempt not answering is ordinary; the Mac may not be hosting yet.
    @Test("Local Network is only named once attempts have actually failed")
    func permissionAdviceIsEarned() {
        let early = PhoneScreenResolver.screen(condition: .listening, reach: .noAnswer, unanswered: 1)
        #expect(early.detail?.contains("Local Network") != true)

        let earned = PhoneScreenResolver.screen(
            condition: .listening, reach: .noAnswer,
            unanswered: PhoneScreenResolver.unansweredBeforeAdvice
        )
        #expect(earned.detail?.contains("Local Network") == true)
    }

    /// The product is wireless. A cable gives the two devices a second path,
    /// and the screen has to say so rather than leave the user guessing why a
    /// wireless bridge behaves oddly while plugged in.
    @Test("a cable is called out wherever the user is waiting on something")
    func cableIsCalledOut() {
        for condition in [PhoneBridgeCondition.off, .listening, .failed] {
            let screen = PhoneScreenResolver.screen(condition: condition, cableAttached: true)
            #expect(screen.detail?.lowercased().contains("cable") == true)
        }
    }

    /// And not while it is working: a warning nobody can act on usefully, over
    /// a bridge that is carrying traffic, is noise.
    @Test("a cable is not nagged about over a working bridge")
    func cableIsNotNaggedOverAWorkingBridge() {
        let screen = PhoneScreenResolver.screen(
            condition: .bridging, egress: .cellular, cableAttached: true
        )
        #expect(screen.detail?.lowercased().contains("cable") != true)
    }

    /// Every state must say something, and offer something. A screen with no
    /// control is a dead end.
    @Test("every combination is complete")
    func everyStateIsComplete() {
        let conditions: [PhoneBridgeCondition] = [.off, .listening, .bridging, .failed, .needsPermission]
        for condition in conditions {
            for step in [PhoneStartStep.idle, .askingMac, .joiningNetwork, .startingTunnel] {
                let screen = PhoneScreenResolver.screen(condition: condition, step: step)
                #expect(!screen.headline.isEmpty)
                #expect(!screen.title.isEmpty)
                #expect(!screen.symbol.isEmpty)
                #expect(!screen.controls.isEmpty)
            }
        }
    }
}

/// Tested 12:14: the Mac sat on office Wi-Fi and its failsafe correctly
/// refused to seize its own radio, while the phone had no Wi-Fi address and so
/// could not ask it to. Neither side was faulty and nothing was ever going to
/// happen — but the screen said "Waiting for your Mac", which is what you say
/// when something is coming.
@Suite("Regression: a wait that will never end says so")
struct NoSharedNetworkRegressionTests {

    /// Names the RADIO, not the network. Being on no network is fine — the
    /// peer-to-peer route reaches the Mac without one. The Wi-Fi switch being
    /// off is the one thing nothing can work around, because joining the
    /// network the Mac raises needs the radio too.
    @Test("no shared network asks for the one thing that cannot be worked around")
    func namesTheAction() {
        let screen = PhoneScreenResolver.screen(condition: .listening, reach: .noSharedNetwork)
        let detail = (screen.detail ?? "").lowercased()
        #expect(detail.contains("wi-fi"))
        #expect(detail.contains("switch has to be on"))
    }

    /// And must NOT ask for a shared network, which is what it used to ask for
    /// and is no longer required.
    @Test("and does not ask for a shared network any more")
    func doesNotDemandASharedNetwork() {
        let screen = PhoneScreenResolver.screen(condition: .listening, reach: .noSharedNetwork)
        #expect(screen.detail?.lowercased().contains("same network") != true)
    }

    /// Never a dead end: whatever it says, there is something to press.
    @Test("and still offers a way to ask again")
    func stillOffersRetry() {
        let screen = PhoneScreenResolver.screen(condition: .listening, reach: .noSharedNetwork)
        #expect(screen.controls.contains(.tryAgain))
    }
}

/// The Wi-Fi radio is the floor the product stands on, and no doorbell can
/// remove it: `NEHotspotConfiguration` is how the phone joins the network the
/// Mac raises, and that is the path every byte of the bridge travels. With the
/// radio off, a Mac that hosted would be broadcasting a network this phone
/// physically cannot join.
@Suite("Regression: the one switch nothing can work around")
struct WiFiSwitchRegressionTests {

    @Test("no shared network offers a way to the Wi-Fi switch")
    func offersTheSwitch() {
        let screen = PhoneScreenResolver.screen(condition: .listening, reach: .noSharedNetwork)
        #expect(screen.controls.first == .openWiFiSettings)
        // And still lets the user ask again, or stop.
        #expect(screen.controls.contains(.tryAgain))
        #expect(screen.controls.contains(.turnOff))
    }

    /// It must say WHY, because "turn Wi-Fi on" reads as busywork otherwise —
    /// the user is not being asked to join anything.
    @Test("and says why the radio is needed, not just that it is")
    func saysWhy() {
        let screen = PhoneScreenResolver.screen(condition: .listening, reach: .noSharedNetwork)
        let detail = (screen.detail ?? "").lowercased()
        #expect(detail.contains("doesn't need to be joined"))
        #expect(detail.contains("carry the traffic"))
    }

    /// Leaving the app is not switching the bridge on, and a control that
    /// claimed otherwise would start a second attempt behind the user's back.
    @Test("opening settings is not treated as a start")
    func notAStart() {
        #expect(!PhoneControl.openWiFiSettings.switchesOn)
        #expect(PhoneControl.openWiFiSettings.leavesTheApp)
        #expect(!PhoneControl.turnOn.leavesTheApp)
        #expect(!PhoneControl.tryAgain.leavesTheApp)
    }

    /// Only where it is the actual obstacle. Offering it while bridging, or
    /// while a start is running, is noise.
    @Test("and is not offered when Wi-Fi is not the problem")
    func onlyWhereItIsTheObstacle() {
        #expect(!PhoneScreenResolver.screen(condition: .bridging, egress: .cellular)
            .controls.contains(.openWiFiSettings))
        #expect(!PhoneScreenResolver.screen(condition: .listening, reach: .noAnswer)
            .controls.contains(.openWiFiSettings))
        #expect(!PhoneScreenResolver.screen(condition: .off).controls.contains(.openWiFiSettings))
    }
}
