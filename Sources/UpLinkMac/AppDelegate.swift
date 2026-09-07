import AppKit
import SwiftUI
import Network
import UserNotifications
import OSLog
import ServiceManagement
import UpLinkKit

/// The Mac's entry point.
///
/// Everything here is passive by design. The app launches at login, installs
/// its status item, advertises itself, and waits — the user drives every
/// session from their phone, so the Mac never needs to be touched. That is the
/// whole of the "works completely backgrounded" requirement on this side.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let log = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "app")

    private var statusItem: NSStatusItem?
    private var devicesWindow: NSWindow?

    private let model = MenuBarModel()
    private let accessPoint = AccessPointHost()
    private var control: ControlListener?
    /// Last known access-point state, refreshed off the main thread. The menu
    /// is rebuilt on every open, and asking the helper synchronously there
    /// would block the menu on an XPC round trip.
    private var accessPointIsUp = false
    private var accessPointBusy = false

    static func main() {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        requestNotificationPermission()

        // Idempotent, so it is safe on every launch. The user approves the
        // helper once, in the same System Settings panel that already approves
        // the network extension — one more switch in a flow that already has
        // one, rather than a new kind of ceremony.
        //
        // Registering does not raise the access point. That is deliberate:
        // installing the app should not silently take over the Wi-Fi radio.
        // Launch with the machine.
        //
        // The Mac in the boot of a car cannot be asked to open an app. If it
        // reboots — and a laptop that is moved, jostled and left for days will
        // — nothing here runs, no access point is hosted, and the phone's only
        // remaining route in is a Bluetooth doorbell nobody is listening for.
        //
        // Idempotent, and it asks for nothing: this is the same Login Items
        // approval the helper already needs.
        do {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
        } catch {
            logAccessPoint.error("could not register for launch at login: \(error.localizedDescription, privacy: .public)")
        }

        accessPoint.register()
        // Report — never fix — a helper left over from an older build. See
        // `reportIfStale`: the only restart an app can perform also returns the
        // service to needing approval, which leaves no helper at all.
        Task { @MainActor in
            await accessPoint.reportIfStale()
            refreshAccessPointState()
            // GATED, and it was not. This runs at every login now that the app
            // registers with SMAppService, so an ungated raise means a laptop
            // rebooting at a desk seizes its own Wi-Fi radio and only gets it
            // back when the stranding guard fires ~50s later — with en0 and the
            // access point fighting over the radio in between.
            //
            // The same rule as the failsafe: host only when there is nothing to
            // lose. At a desk the menu bar is right there.
            if !macHasAnotherNetwork() { hostAccessPointIfNeeded() }
        }

        // WITHOUT THIS THE APP DOES NOTHING AT ALL, and it was deleted by a
        // tidy-up that removed an adjacent dead function and took 58 lines.
        //
        // `start()` is what brings up the route tunnel and the proxy extension
        // and begins polling them. Without it the app launches, shows a menu
        // bar, advertises over Bluetooth and answers the phone — while the
        // route tunnel stays Disconnected, the extension never runs, and not a
        // single IPC message is exchanged. Every symptom sits downstream: the
        // phone joins, the Mac announces a peer nothing receives, no session
        // forms, no flow is claimed, and the phone waits forever for a Mac that
        // is running and idle.
        model.start()

        // The doorbell the phone rings to start us. The phone cannot ask over
        // the access point, because asking is what raises it.
        // Waking makes the interface list briefly untrustworthy, and the
        // reported failure was a lid closing. See SelfHostPolicy.wakeGrace.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.lastWake = Date()
                self?.noNetworkStreak = 0
            }
        }

        // THE ONE THING THE PHONE CANNOT DO FOR ITSELF.
        //
        // The failsafe covers a car, where the Mac is alone and hosts unasked.
        // It deliberately stays silent at a desk, where the Mac has a network
        // and seizing the radio would be wrong — which left pressing Connect on
        // the phone with nothing to travel down, and the phone waiting for a
        // network that was never going to appear.
        //
        // This is that missing path, over the network the two already share. A
        // person asking is exactly the case where taking the radio is correct,
        // so it is not gated the way the automatic triggers are.
        let control = ControlListener { [weak self] command in
            guard let self else { return }
            switch command {
            case .raiseAccessPoint:
                // Clears an earlier Stop: someone asking now outranks a switch
                // flipped hours ago about a different situation.
                accessPointStoppedAt = nil
                logAccessPoint.error("the phone asked us to host")
                hostAccessPointIfNeeded(explicit: true)

            case .lowerAccessPoint:
                // THE LIVE STATE, not the cached flag. `accessPointIsUp` is
                // refreshed on a five-second poll, so a Stop pressed during the
                // window between a raise and the next refresh was dropped in
                // silence — the exact complaint that Stop does not always stop.
                guard TransportParameters.hostedNetworkAddressExists else {
                    logAccessPoint.error("asked to stop hosting, but nothing is hosted")
                    return
                }

                // NO LONGER REFUSED WHEN THERE IS NOWHERE TO GO BACK TO.
                //
                // This used to keep hosting when the Mac had no other network,
                // on the reasoning that an idle access point costs nothing and
                // coming down in a car strands the Mac. That reasoning is right
                // about the *automatic* guard and wrong here: a person pressing
                // Turn Off has said what they want, and a Stop that silently
                // does not stop is the complaint this whole path exists to fix.
                //
                // The strand it was guarding against is real but bounded — the
                // Stop is honoured for ten minutes and then the failsafe hosts
                // again on its own, so the Mac cannot be left unreachable
                // indefinitely. See `SelfHostPolicy.stopHonouredFor`.
                logAccessPoint.error("the phone asked us to stop hosting")
                lowerAccessPointOnRequest()
            }
        }
        control.start()
        self.control = control

        // A SESSION ENDING RE-ARMS THE GUARD that stops hosting when the phone
        // does not come back.
        //
        // This lives here, at the top level, and NOT inside whatever starts the
        // doorbell. It sat inside `startBeacon()` — so deleting the beacon
        // would have taken it silently, and the Mac would host forever after a
        // session ended: "Stop did not stop", verbatim. This repository has
        // already lost `model.start()` and `announcePeerIfPossible()` to
        // exactly that shape, both times to a deletion that looked local.
        //
        // Nothing is lost if the phone returns: the guard checks for a live
        // session before acting, so reconnecting inside the window is a no-op.
        model.observe { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let connected = self.model.status.isConnected
                if self.wasConnected, !connected { self.stopHostingIfNothingConnects(.afterSession) }
                self.wasConnected = connected
            }
        }


        // THE FAILSAFE, and it is what makes the car work.
        //
        // Reported from a real trip: it worked at a desk and did not work with
        // the Mac in the boot. Everything rested on the Bluetooth doorbell
        // reaching from the front seat into a metal box through a seat back,
        // which is exactly where BLE gives up — and if it does not arrive, the
        // access point is never raised and there is no second way to ask.
        //
        // So the Mac hosts on its own whenever it has NOTHING TO LOSE by doing
        // so. With no other network there is no radio being taken from the
        // user, nothing is being interrupted, and hosting unasked cannot be
        // wrong. With a network of its own it keeps waiting to be asked, which
        // is the desk behaviour and stays unchanged.
        //
        // This is not the timer that was deleted. That one re-raised on a blip
        // during the access point's own startup and tore it down; this one is
        // gated on a live session, on the raise cooldown, and on the Mac being
        // genuinely alone.
        Timer.scheduledTimer(
            withTimeInterval: SelfHostPolicy.checkInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.considerHosting() }
        }

        // TELLING THE EXTENSION WHERE THE PHONE IS, which is a different job
        // from hosting and must not share a timer with it again.
        //
        // These two lived in one block, and deleting that block to stop the
        // access point being re-raised on a schedule silently took this with
        // it. The Mac then never announced a peer, so the extension never
        // dialled, so there was no session, so the proxy claimed no flows and
        // every packet fell into the dead-end route tunnel — "route: packets
        // 101 — flows the proxy did NOT claim". The bridge looked connected
        // from the phone and carried nothing.
        //
        // This one is safe to repeat where the other was not: it sends an IPC
        // message naming an address, and the extension ignores a repeat of what
        // it is already dialling. Nothing is torn down and rebuilt.
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshAccessPointState()
                await self.model.announcePeerIfPossible()
            }
        }
    }

    // MARK: The access point

    /// Whether this Mac has some network of its own besides the one it hosts.
    ///
    /// Decides whether hosting costs the user anything. At a desk it does — the
    /// radio is carrying their Wi-Fi, and seizing it unasked would be rude. In
    /// a car it costs nothing, because there is nothing else there.
    ///
    /// Tunnels are excluded because the product's own route tunnel is always up
    /// and would otherwise look like a working network. Link-local is excluded
    /// because a self-assigned 169.254 address means DHCP failed, which is the
    /// opposite of having a network.
    private func macHasAnotherNetwork() -> Bool {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
        defer { freeifaddrs(addresses) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: pointer.pointee.ifa_name)
            guard !name.hasPrefix("lo"), !name.hasPrefix("utun"),
                  !name.hasPrefix("bridge"), !name.hasPrefix("ap"),
                  pointer.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let socketAddress = pointer.pointee.ifa_addr,
                  socketAddress.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                socketAddress, socklen_t(socketAddress.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let address = String(cString: host)
            if address.hasPrefix("169.254") { continue }
            return true
        }
        return false
    }

    /// Gives the Mac its own network back if hosting produced no bridge.
    ///
    /// **Hosting costs the user everything until it pays off.** Raising the
    /// access point takes the Wi-Fi radio, so from that moment the Mac has no
    /// internet of its own — and if no session forms, it has none at all. That
    /// is strictly worse than never having tried, and it is the state the user
    /// found themselves in: the network "working" meant the internet was gone.
    ///
    /// So hosting is on probation. If no session appears within the window, the
    /// access point comes down and the Mac rejoins whatever it was on. The
    /// phone can always ask again — the doorbell is listening, and the failsafe
    /// re-hosts on its own when there is no network to lose.
    /// Why the guard was armed, which decides how patient it is.
    private enum StrandingReason {
        /// The access point has just gone up and nobody has arrived yet. Be
        /// patient: this is the window in which a phone is doing exactly what
        /// it is supposed to be doing.
        case afterRaise
        /// A bridge was live and has ended. Be prompt: the thing this was
        /// waiting for has already happened and then stopped, so there is no
        /// arrival to leave room for.
        case afterSession
    }

    private func stopHostingIfNothingConnects(_ reason: StrandingReason = .afterRaise) {
        strandingGuard?.cancel()
        let armedAt = Date()

        // CHECKED REPEATEDLY, AND EXTENDED WHILE SOMETHING IS ARRIVING.
        //
        // A single shot fifty seconds after the raise took the access point
        // down underneath a phone that was still trying to join it — observed
        // 01:10:59. The access point itself takes about ten seconds to appear,
        // and the phone then retries the join for up to forty; the old window
        // could expire before the phone had finished doing exactly what it was
        // supposed to be doing, and the user saw a network that vanished as
        // they reached for it.
        //
        // A DHCP lease written after the raise is proof that a client
        // associated. That is the moment to stop counting down and start giving
        // it room to finish — while still lowering eventually, because a client
        // that joins and never bridges must not hold the radio forever.
        strandingGuard = Task { @MainActor [weak self] in
            var deadline = armedAt.addingTimeInterval(
                reason == .afterRaise ? Self.strandingTimeout : Self.strandingAfterSession
            )
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.strandingCheckInterval))
                guard !Task.isCancelled, let self else { return }
                guard !self.model.status.isConnected else { return }
                guard TransportParameters.hostedNetworkAddressExists else { return }
                // Only when there is something to go back to. With no other
                // network — the car — coming down strands the Mac just as
                // surely, and leaves the phone no way in either.
                guard self.macHasAnotherNetwork() || self.hadAnotherNetworkBeforeHosting else {
                    return
                }

                // Only while waiting for a first arrival. After a session
                // has ended the lease file still carries the phone that just
                // left, and extending on it would hold the radio for another
                // ninety seconds every time the user pressed Turn Off.
                if reason == .afterRaise, let joined = Self.lastClientJoined(after: armedAt) {
                    let extended = joined.addingTimeInterval(Self.strandingGraceAfterClient)
                    if extended > deadline {
                        deadline = extended
                        self.logAccessPoint.error("a client joined — giving it longer to bridge")
                    }
                }

                guard Date() >= deadline else { continue }
                self.logAccessPoint.error(
                    "no bridge after \(Int(Date().timeIntervalSince(armedAt)), privacy: .public)s — giving the Mac its network back"
                )
                _ = await self.accessPoint.lower()
                await self.settle(expecting: false)
                return
            }
        }
    }

    /// When a client last took a DHCP lease, if that was after `moment`.
    ///
    /// The lease file is rewritten as clients join, so its modification time is
    /// the cheapest honest answer to "has anything associated since the raise?"
    /// — and it needs no privileged access.
    private static func lastClientJoined(after moment: Date) -> Date? {
        guard let attributes = try? FileManager.default
            .attributesOfItem(atPath: DHCPLease.path),
              let modified = attributes[.modificationDate] as? Date,
              modified > moment
        else { return nil }
        return modified
    }

    /// How long to wait with nothing associating at all.
    ///
    /// Covers the access point appearing (about ten seconds) plus the phone's
    /// own join retries (up to forty), with room to spare. The old fifty
    /// expired inside that.
    private static let strandingTimeout: TimeInterval = 120
    /// How long a client that has joined gets to actually bridge.
    private static let strandingGraceAfterClient: TimeInterval = 90
    /// How long to keep hosting after a bridge that was live has ended.
    ///
    /// Short: the phone has already been and gone. Long enough that a session
    /// dropping and immediately re-forming is not punished with a rebuild of
    /// the whole access point.
    private static let strandingAfterSession: TimeInterval = 20
    private static let strandingCheckInterval: TimeInterval = 10
    private var strandingGuard: Task<Void, Never>?
    /// Consecutive checks that found no network of our own. The threshold and
    /// the interval live in ``SelfHostPolicy``, where they are asserted.
    private var noNetworkStreak = 0
    /// When the machine last woke. Waking is when an interface is most likely
    /// to read as absent on its way back, and the reported failure was a lid.
    private var lastWake = Date.distantPast

    /// Last observed session state, so the transition to "ended" can be seen.
    private var wasConnected = false
    /// Whether the Mac had a network of its own when it started hosting.
    private var hadAnotherNetworkBeforeHosting = false

    /// Asks ``SelfHostPolicy`` whether to start hosting, and does what it says.
    ///
    /// Gathers facts and applies a verdict; it decides nothing itself. The
    /// decision moved to the kit because it lived here, where the test bundle
    /// cannot reach it — and the bug it exists to prevent shipped without a
    /// test for exactly that reason.
    private func considerHosting() {
        let decision = SelfHostPolicy.decide(
            streak: noNetworkStreak,
            hasOwnNetwork: macHasAnotherNetwork(),
            hostedNetworkUp: TransportParameters.hostedNetworkAddressExists,
            sessionLive: model.status.isConnected,
            secondsSinceWake: Date().timeIntervalSince(lastWake),
            secondsSinceLastRaise: lastRaise.map { Date().timeIntervalSince($0) }
        )

        switch decision {
        case .reset:
            if noNetworkStreak > 0 { logAccessPoint.error("not hosting — the streak is dropped") }
            noNetworkStreak = 0

        case let .wait(streak):
            if streak != noNetworkStreak {
                logAccessPoint.error(
                    "no network seen (\(streak, privacy: .public)/\(SelfHostPolicy.checksBeforeHosting, privacy: .public)) — waiting before hosting"
                )
            }
            noNetworkStreak = streak

        case .host:
            noNetworkStreak = 0
            // A Stop means "give me my network back". With no network to give
            // back it means nothing, so it is not allowed to strand the Mac —
            // which is what it did in the car, where a switch flipped at a desk
            // hours earlier was still in force with no way to reach the machine.
            accessPointStoppedAt = nil
            logAccessPoint.error("no network of our own — hosting without being asked")
            hostAccessPointIfNeeded()
        }
    }

    /// Brings the network up unless the user switched it off by hand.
    ///
    /// Deliberately not the same thing as `toggleAccessPoint`: this one never
    /// takes the radio back from a user who asked for it, which is the
    /// difference between a product that heals itself and one that fights you.
    /// - Parameter explicit: whether a person asked for this, as opposed to the
    ///   failsafe deciding on its own. **A person outranks the guards.** They
    ///   exist to stop automatic behaviour doing the wrong thing unattended;
    ///   applied to a button press they turn it into a button that does
    ///   nothing, which is the complaint they were meant to prevent.
    private func hostAccessPointIfNeeded(explicit: Bool = false) {
        // EVERY REFUSAL SAYS SO. All four of these used to return in silence,
        // so a phone whose request was dropped here and a phone whose request
        // never arrived produced identical logs — and the answer to "the button
        // does nothing" was unobtainable from either side.
        guard explicit || !accessPointStoppedByUser else {
            logAccessPoint.error("not hosting: stopped by the user")
            return
        }
        guard !accessPointBusy else {
            logAccessPoint.error("not hosting: a raise is already running")
            return
        }
        // NEVER while a session is live. Raising re-applies the Internet
        // Sharing configuration, which restarts the access point and drops
        // every client on it — so a re-host during a working bridge does not
        // repair anything, it destroys the thing it was meant to protect.
        guard !model.status.isConnected else {
            logAccessPoint.error("not hosting: a session is already live")
            return
        }
        // DEFERRED, NOT DROPPED, when a person asked.
        //
        // Observed 00:14:33 and 00:14:37 — two raises four seconds apart, each
        // restarting sharing, so the access point never had time to finish
        // coming up before it was torn down again. That is a real hazard and
        // the cooldown is the right answer to it for the *failsafe*.
        //
        // Applied to a button press it was the wrong answer: the natural
        // response to nothing happening is to press again, and for the next
        // forty-five seconds every press was discarded in silence. So an
        // explicit request gets the shorter window that actually covers an
        // access point coming up, and if even that has not passed the request
        // is remembered and served the moment it does.
        let cooldown = explicit ? Self.explicitRaiseCooldown : Self.raiseCooldown
        if let lastRaise, Date().timeIntervalSince(lastRaise) < cooldown {
            logAccessPoint.error("access point was raised recently — not raising again yet")
            if explicit { deferRaise(until: lastRaise.addingTimeInterval(cooldown)) }
            return
        }
        Task { @MainActor in
            // ONE DEFINITION OF "UP", and this is the one the rest of the
            // product uses. The helper's answer tested `bridge100` for
            // `IFF_RUNNING`, which this repository already records as
            // unreliable on that interface — so the two could disagree, and a
            // disagreement here means either a raise that restarts sharing
            // under a phone that is joining, or a raise skipped against a
            // bridge that is not actually carrying anything.
            guard !TransportParameters.hostedNetworkAddressExists else {
                logAccessPoint.error("not hosting: the access point is already up")
                if !accessPointIsUp { accessPointIsUp = true; refreshStatusItem() }
                return
            }

            // NO "IS IT REALLY DOWN?" CHECK ANY MORE, and removing it was
            // required rather than tidy.
            //
            // It existed to stop the periodic re-host from acting on a blip —
            // the access point flaps briefly when the first client associates.
            // With the timer gone, both remaining callers are somebody asking:
            // the app launching, and the phone pressing Connect. Making a
            // person ask twice is not caution, it is a bug, and this guard
            // would have silently stopped the Mac hosting at launch at all.
            accessPointBusy = true
            lastRaise = Date()
            hadAnotherNetworkBeforeHosting = macHasAnotherNetwork()
            refreshStatusItem()

            // RELEASED ON A TIMER AS WELL AS ON COMPLETION.
            //
            // `accessPointBusy` is only cleared after `raise()` returns, and
            // `raise()` waits on the root helper — which takes an XPC round
            // trip, a `SCPreferencesLock(_, true)` that waits forever by
            // design, and two `Process` launches. A helper that is alive but
            // wedged never returns and never errors, and the flag would then be
            // set for the life of the app: every later request from the phone
            // dropped, silently, with the Mac apparently running fine.
            let release = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.raiseTimeout))
                guard !Task.isCancelled, let self, self.accessPointBusy else { return }
                self.logAccessPoint.error("the raise has not returned — releasing the guard so the next request is not dropped")
                self.accessPointBusy = false
            }
            let failure = await accessPoint.raise()
            release.cancel()
            stopHostingIfNothingConnects()
            accessPointBusy = false
            if let failure {
                // Not an alert. This runs unattended and on a timer; a modal
                // every thirty seconds would be worse than the fault.
                logAccessPoint.error("auto-host failed: \(failure, privacy: .public)")
            }
            await settle(expecting: true)
        }
    }

    private let logAccessPoint = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "ap")
    /// When an explicit Stop was last pressed, or nil if it never was.
    ///
    /// A timestamp rather than a flag, because "off" and "off forever" are
    /// different requests — see ``SelfHostPolicy/stopHonouredFor``.
    private var accessPointStoppedAt: Date?

    /// Whether a Stop is still suppressing automatic hosting.
    private var accessPointStoppedByUser: Bool {
        SelfHostPolicy.stopStillHonoured(stoppedAt: accessPointStoppedAt)
    }
    /// When the access point was last asked to come up.
    ///
    /// Raising is not idempotent: it re-applies the sharing configuration and
    /// macOS rebuilds the access point from scratch, dropping every client. So
    /// two raises close together are strictly worse than one, and there are now
    /// three callers — the launch, the timer, and the phone's doorbell — that
    /// can all fire within seconds of each other.
    private var lastRaise: Date?
    /// Long enough to cover a raise actually completing: measured at about ten
    /// seconds from the helper being asked to `bridge100` appearing, with the
    /// interface settling for a few seconds after that.
    private static let raiseCooldown: TimeInterval = 45
    /// The cooldown a person's own request has to clear.
    ///
    /// Short enough not to discard a press, long enough to cover an access
    /// point that is still coming up — measured at about ten seconds from the
    /// helper being asked to `bridge100` appearing.
    private static let explicitRaiseCooldown: TimeInterval = 15
    private var deferredRaise: Task<Void, Never>?

    /// Holds a request that arrived inside the cooldown, and serves it after.
    ///
    /// The point is that a press is never simply thrown away. One pending
    /// request is enough: three impatient taps mean the same thing as one.
    private func deferRaise(until moment: Date) {
        guard deferredRaise == nil else { return }
        logAccessPoint.error("holding the request until the access point has settled")
        deferredRaise = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, moment.timeIntervalSinceNow) + 1))
            guard !Task.isCancelled, let self else { return }
            self.deferredRaise = nil
            guard !TransportParameters.hostedNetworkAddressExists else { return }
            self.logAccessPoint.error("serving the request that was held")
            self.hostAccessPointIfNeeded(explicit: true)
        }
    }

    /// Stops hosting because a person asked, with none of the automatic guards.
    ///
    /// Separate from `toggleAccessPoint` deliberately: that one reads a cached
    /// flag and puts a modal alert on screen, and this runs on a Mac in the
    /// boot of a car with nobody to dismiss it.
    private func lowerAccessPointOnRequest() {
        guard !accessPointBusy else {
            logAccessPoint.error("not stopping yet: a raise is already running")
            return
        }
        accessPointStoppedAt = Date()
        deferredRaise?.cancel()
        deferredRaise = nil
        strandingGuard?.cancel()
        accessPointBusy = true
        refreshStatusItem()
        Task { @MainActor in
            let failure = await accessPoint.lower()
            accessPointBusy = false
            if let failure {
                logAccessPoint.error("could not stop hosting: \(failure, privacy: .public)")
            }
            await settle(expecting: false)
        }
    }
    /// How long a raise may take before the guard is released regardless.
    ///
    /// Generous: a real raise is about ten seconds and the point is only to
    /// stop one wedged call disabling every future request.
    private static let raiseTimeout: TimeInterval = 30

    /// Raises or lowers the Mac's network.
    ///
    /// Hosting takes the Wi-Fi radio, so this is never done implicitly — not on
    /// launch, not on pairing. It is one deliberate action with one obvious
    /// inverse, which is the same rule Disconnect had to learn: an action with
    /// no inverse in the UI is a bug, not a missing feature.
    @objc private func toggleAccessPoint() {
        guard !accessPointBusy else { return }
        let wasUp = accessPointIsUp
        // Remembered, so the thirty-second re-host does not undo a Stop the
        // user just asked for.
        accessPointStoppedAt = wasUp ? Date() : nil
        accessPointBusy = true
        refreshStatusItem()

        Task { @MainActor in
            if !wasUp {
                // THE DELIBERATE PATH MUST BE AS SAFE AS THE AUTOMATIC ONE, and
                // it was not. A menu Start took the radio and armed nothing, so
                // if no phone ever arrived the Mac sat with no internet until
                // somebody noticed. The automatic raise has always armed this.
                //
                // `lastRaise` is SET but never checked here. Raising is not
                // idempotent, so the failsafe must back off after a manual
                // start — but refusing a person's click silently is its own
                // bug, and `accessPointBusy` already covers a double click.
                lastRaise = Date()
                hadAnotherNetworkBeforeHosting = macHasAnotherNetwork()
            }
            let failure = wasUp ? await accessPoint.lower() : await accessPoint.raise()
            if !wasUp { stopHostingIfNothingConnects() }
            accessPointBusy = false

            if let failure {
                // Said out loud rather than logged and swallowed. "Not
                // bridging" with no cause is the failure LinkStatus exists to
                // prevent, and this is the one cause the user can act on.
                let alert = NSAlert()
                alert.messageText = wasUp
                    ? "Could not stop the UpLink network"
                    : "Could not start the UpLink network"
                alert.informativeText = failure
                alert.runModal()
            }

            // Read back from the interfaces rather than assuming the call did
            // what it said. The preference file is input, not output, and has
            // been observed disagreeing with what is actually running.
            //
            // AND WAIT FOR IT. Measured on hardware 2026-08-20: the helper
            // returns as soon as configd accepts the change, but `bridge100`
            // took a further EIGHT SECONDS to appear (raise logged at
            // 20:53:36, address at 20:53:44). Reading once, immediately, always
            // saw "down" — so the menu kept offering Start for a network that
            // was already up, and the logs show it being clicked five times.
            await settle(expecting: !wasUp)
        }
    }

    /// Polls until the access point reaches the expected state, or gives up.
    ///
    /// Gives up rather than waiting forever, and shows whatever is true when it
    /// does: a button stuck on "Working…" is worse than one that admits the
    /// state it can actually see.
    private func settle(expecting expected: Bool) async {
        for _ in 0 ..< 20 {
            let up = await accessPoint.isUp()
            if up != accessPointIsUp {
                accessPointIsUp = up
                refreshStatusItem()
            }
            if up == expected { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Asks for the password the user set on the network in System Settings.
    ///
    /// It cannot be discovered. `com.apple.airport.preferences.plist` holds the
    /// live software-AP configuration and SIP makes it unreadable even to root,
    /// so there is no privilege level at which the Mac can look this up. The
    /// phone needs it to join, so someone has to say it once — and once is the
    /// whole of it, because it is stored and travels over the pairing channel
    /// from then on.
    @objc private func setNetworkPassword() {
        let alert = NSAlert()
        alert.messageText = "UpLink network password"
        alert.informativeText =
            "Type the password you set for Internet Sharing in System Settings → "
            + "General → Sharing → Internet Sharing → Wi-Fi Options.\n\n"
            + "macOS does not let any app read it, so UpLink cannot find it for you. "
            + "Your iPhone needs it to join the network on its own."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = accessPoint.credentials.passphrase
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let typed = field.stringValue
        // WPA2 refuses anything outside 8...63 characters, and it refuses it
        // deep inside Internet Sharing rather than here — so it is caught here.
        guard (8 ... 63).contains(typed.count) else {
            let problem = NSAlert()
            problem.messageText = "That password will not work"
            problem.informativeText =
                "A Wi-Fi password has to be between 8 and 63 characters. "
                + "That is a WPA2 rule, not UpLink's."
            problem.runModal()
            return
        }
        accessPoint.setPassphrase(typed)
    }

    private func refreshAccessPointState() {
        Task { @MainActor in
            let up = await accessPoint.isUp()
            guard up != accessPointIsUp else { return }
            accessPointIsUp = up
            refreshStatusItem()
        }
    }

    // MARK: Status item

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Template image so the system tints it correctly for light, dark, and
        // selected menu bars, per the HIG.
        let image = NSImage(systemSymbolName: "personalhotspot", accessibilityDescription: "UpLink")
        image?.isTemplate = true
        item.button?.image = image
        item.menu = buildMenu()
        statusItem = item
    }

    private func refreshStatusItem() {
        statusItem?.menu = buildMenu()
        // Reflect a degraded bridge in the menu bar itself, not just inside the
        // menu — the user should not have to open it to find out.
        //
        // The glyphs are about the RADIO now, not a cable. Each one answers a
        // different question at a glance, which is the whole point of a menu
        // bar icon: is the network up, has the phone arrived, is traffic
        // actually going out over cellular.
        let symbol: String
        switch model.status {
        // Bridging, over cellular: the thing the product exists to do.
        case .connected(_, .cellular): symbol = "antenna.radiowaves.left.and.right"
        // Connected but NOT over cellular. Deliberately an alarm rather than a
        // quieter variant — a bridge that silently egresses over Wi-Fi looks
        // identical to one that works and is the failure worth shouting about.
        case .connected: symbol = "exclamationmark.triangle"
        // No access point: nothing can reach this Mac at all.
        case .accessPointDown: symbol = "wifi.slash"
        // Hosting, waiting for the phone to join.
        case .waitingForPhone, .waitingForCable: symbol = "wifi"
        // The phone is on the network but not yet bridging.
        case .deviceNotResponding, .deviceNotPaired: symbol = "wifi.exclamationmark"
        case .connecting: symbol = "wifi"
        case .pairingLost: symbol = "exclamationmark.triangle"
        case .failed, .needsApproval: symbol = "exclamationmark.triangle"
        case .switchedOff: symbol = "antenna.radiowaves.left.and.right.slash"
        case .installingExtension: symbol = "antenna.radiowaves.left.and.right.slash"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "UpLink")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }

    /// A menu, not a popover — the HIG is explicit about this for menu bar
    /// extras, and anything that genuinely needs richer UI lives in the
    /// Devices window instead.
    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let header = NSMenuItem(title: model.statusHeadline, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if let detail = model.statusDetail {
            let item = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(
                string: detail,
                attributes: [
                    .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // Disconnect needs an inverse. Without one it was a one-way door: the
        // only route back to a working bridge was to unplug the cable and plug
        // it in again, which nothing on screen suggested.
        if model.userDisconnected {
            menu.addItem(
                NSMenuItem(title: "Reconnect", action: #selector(reconnect), keyEquivalent: "")
            )
        } else if model.status.isConnected {
            menu.addItem(
                NSMenuItem(title: "Disconnect", action: #selector(disconnect), keyEquivalent: "")
            )
        }

        // The access point is the one thing in this menu the user can act on
        // that is not about the phone. It is listed first for that reason:
        // with the network down, nothing else in here can work.
        let apTitle: String
        if accessPointBusy {
            apTitle = "Working…"
        } else if accessPointIsUp {
            apTitle = "Stop “\(accessPoint.credentials.ssid)”"
        } else {
            apTitle = "Start “\(accessPoint.credentials.ssid)”"
        }
        let apItem = NSMenuItem(
            title: apTitle, action: #selector(toggleAccessPoint), keyEquivalent: ""
        )
        apItem.isEnabled = !accessPointBusy
        menu.addItem(apItem)

        // The password cannot be read from the system either — same protected
        // store as the name — so it is asked for once rather than guessed at.
        menu.addItem(NSMenuItem(
            title: "Set Network Password…", action: #selector(setNetworkPassword), keyEquivalent: ""
        ))

        menu.addItem(.separator())

        let codeItem = NSMenuItem(
            title: "Show Pairing Code…", action: #selector(showPairingCode), keyEquivalent: ""
        )
        menu.addItem(codeItem)

        menu.addItem(
            NSMenuItem(title: "Devices…", action: #selector(showDevices), keyEquivalent: ",")
        )

        menu.addItem(.separator())

        // The privacy badge from the spec: a plain statement, always visible.
        let privacy = NSMenuItem(title: "Traffic is routed locally to your iPhone only", action: nil, keyEquivalent: "")
        privacy.isEnabled = false
        privacy.attributedTitle = NSAttributedString(
            string: "Routed locally to your iPhone — no servers involved",
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        )
        menu.addItem(privacy)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit UpLink", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil {
            item.target = self
        }
        return menu
    }

    // MARK: Actions

    @objc private func reconnect() {
        model.reconnect()
    }

    @objc private func disconnect() {
        model.disconnect()
    }

    @objc private func showPairingCode() {
        model.beginPairing()
        showDevices()
    }

    @objc private func showDevices() {
        if devicesWindow == nil {
            let hosting = NSHostingController(rootView: DevicesView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "UpLink"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 460, height: 420))
            window.isReleasedWhenClosed = false
            window.center()
            devicesWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        devicesWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() {
        model.stop()
        NSApplication.shared.terminate(nil)
    }

    // MARK: Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            if let error { self.log.error("notification auth: \(error.localizedDescription, privacy: .public)") }
            else { self.log.info("notification auth granted: \(granted)") }
        }
    }

    /// Told once when the cable comes out mid-session.
    ///
    /// Replaces the Wi-Fi watchdog, which warned that Wi-Fi had been available
    /// for two minutes and it was time to stop draining the phone. That advice
    /// no longer applies: the bridge runs over the cable, which is also
    /// charging the phone, so there is nothing to preserve by disconnecting.
    /// What the user does need telling is the opposite — the link they were
    /// using has physically gone.
    private func notifyCableRemoved() {
        let content = UNMutableNotificationContent()
        content.title = "iPhone disconnected"
        content.body = "UpLink stopped bridging when your iPhone left the network."
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "uplink.phone-left",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
