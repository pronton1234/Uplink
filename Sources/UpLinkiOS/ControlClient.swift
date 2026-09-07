import Foundation
import Network
import UpLinkKit
import OSLog

/// Asks the Mac to start or stop hosting, over the network the two share.
///
/// **Four routes, raced, because none of them is dependable alone.**
///
/// 1. **The hosted gateway.** While the Mac is hosting it is always at
///    `192.168.2.1`, and the phone is on that network by definition at the
///    moment it wants to *stop*. No discovery.
/// 2. **The last address that worked.** Remembered across launches, so a desk
///    that worked once keeps working. Useless the first time, by definition.
/// 3. **Bonjour.** The only route that can find a Mac never seen before — and
///    the least reliable thing in the system. iOS gates it behind Local Network
///    permission and a denial is *silent*: the browse simply never returns a
///    result, which from here is indistinguishable from there being no Mac.
///    Plenty of ordinary networks filter multicast DNS as well.
/// 4. **A sweep of this phone's own subnet**, on the fixed control port. This is
///    what makes a first connection work on a network where discovery does not.
///    The Mac is right there and reachable; the phone simply has to try the
///    addresses instead of asking who is present.
///
/// **A phone with no local network is answered instantly and truthfully.** On
/// cellular alone there is nothing to send over and nothing to wait for — and
/// nothing is wrong: that is a car, where the Mac has no network either and is
/// already hosting unasked. Spending eight seconds discovering this in front of
/// a button someone just pressed was the worst of both.
final class ControlClient: NSObject, @unchecked Sendable {

    private let log = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "control")
    private let queue = DispatchQueue(label: "com.uplink.app.control")
    private static let lastAddressKey = "UpLinkLastControlAddress"

    /// How many sweep connections to open at once.
    ///
    /// A whole `/24` opened simultaneously is a burst iOS throttles; in waves it
    /// is barely noticeable and finishes in about a second either way.
    private static let sweepWave = 48
    private static let sweepWaveInterval: TimeInterval = 0.2

    private var browser: NWBrowser?
    private var connections: [NWConnection] = []
    private var waiter: CheckedContinuation<ControlOutcome, Never>?
    private var timeout: DispatchWorkItem?
    private var generation = 0

    /// The address the Mac last answered on, if any.
    private var lastKnownAddress: String? {
        get { UserDefaults.standard.string(forKey: Self.lastAddressKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastAddressKey) }
    }

    /// Sends one command, reporting what became of it.
    ///
    /// - Parameter timeoutSeconds: bounded because this sits in front of an
    ///   action the user is waiting on. The direct routes answer in
    ///   milliseconds when they work; the budget is for discovery and the sweep.
    func send(_ command: ControlCommand, timeoutSeconds: TimeInterval = 8) async -> ControlOutcome {
        // NOT A GATE. This used to return here without dialling anything when
        // the phone reported no Wi-Fi address, on the reasoning that there is
        // then provably nothing to dial.
        //
        // The reasoning is right and the code was still wrong: it made one
        // reading of one interface the single point of failure for all four
        // routes. If `LocalInterface` is ever wrong — an address not assigned
        // yet, an interface between states, a future iOS that names things
        // differently — every route is disabled at once and the phone reports
        // "no path to the Mac" without having tried to find one.
        //
        // So the reading only decides how long to wait and what to call the
        // silence. The direct dials cost milliseconds when there is no network;
        // they are not worth refusing to make.
        let local = LocalInterface.wifiIPv4()
        if local == nil {
            log.error("control: this phone reports no Wi-Fi — trying the direct routes anyway")
            PhoneDiagnosticLog.shared.write("control: phone reports no Wi-Fi — trying anyway")
        }

        // THE FULL BUDGET WHEN THERE IS NO NETWORK, which is the opposite of
        // what this did a moment ago.
        //
        // It used to cut the wait to three seconds on the reasoning that a
        // phone with no address has only the two direct dials to make and they
        // fail fast. That stopped being true the moment the browse became
        // peer-to-peer: with no shared network AWDL is the *only* route left,
        // it is discovery rather than a dial, and three seconds is not enough
        // for it. Cutting the budget would have disabled the one route added to
        // fix this exact case.
        let budget = timeoutSeconds

        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                // THE NEWEST COMMAND WINS, and the old one is abandoned.
                //
                // A second send used to be refused outright, which is wrong for
                // a channel carrying start and stop. Turn Off pressed while an
                // automatic re-ask was still racing its eight-second budget was
                // discarded on the spot — and the caller was told "no Mac
                // reachable", which is a different fact and not a true one. A
                // person pressing Stop has superseded whatever was in flight.
                if waiter != nil {
                    log.error("control: superseding a send that was still in flight")
                    PhoneDiagnosticLog.shared.write("control: superseded an in-flight send")
                    finish(.noAnswer)
                }
                waiter = continuation
                generation &+= 1
                let generation = generation

                let work = DispatchWorkItem { [self] in
                    log.error("control: no route to the Mac answered")
                    if let local {
                        PhoneDiagnosticLog.shared.write(
                            "control: on \(local.ip), swept \(local.netmask) — nothing answered"
                        )
                        finish(.noAnswer)
                    } else {
                        PhoneDiagnosticLog.shared.write("control: no Wi-Fi and no direct route answered")
                        // Named for what it is only once the direct routes have
                        // actually been tried and failed.
                        finish(.noSharedNetwork)
                    }
                }
                timeout = work
                queue.asyncAfter(deadline: .now() + budget, execute: work)

                // Routes 1 and 2: no discovery, usually instant.
                dial(host: ControlChannel.hostedGateway, sending: command)
                if let remembered = lastKnownAddress, remembered != ControlChannel.hostedGateway {
                    dial(host: remembered, sending: command)
                }

                // Route 3: finds an address nobody knows — when it is allowed to.
                startBrowsing(sending: command)

                // Route 4: finds it when route 3 is not allowed to. Needs an
                // address of our own to know which addresses to try.
                if let local {
                    startSweep(from: local, sending: command, generation: generation)
                }
            }
        }
    }

    // MARK: On the control queue

    /// Tries every address on this phone's subnet, nearest first, in waves.
    ///
    /// The route that does not depend on being allowed to discover anything.
    private func startSweep(
        from local: LocalInterface.Address, sending command: ControlCommand, generation: Int
    ) {
        let candidates = SubnetSweep.candidates(address: local.ip, netmask: local.netmask)
        guard !candidates.isEmpty else { return }
        log.error("control: sweeping \(candidates.count, privacy: .public) addresses on this subnet")

        for (index, wave) in stride(from: 0, to: candidates.count, by: Self.sweepWave).enumerated() {
            let slice = Array(candidates[wave..<min(wave + Self.sweepWave, candidates.count)])
            queue.asyncAfter(deadline: .now() + Double(index) * Self.sweepWaveInterval) { [self] in
                // Abandoned the moment anything answers, or the attempt is
                // replaced: the later waves are pure cost once a route is home.
                guard self.generation == generation, waiter != nil else { return }
                for host in slice { dial(host: host, sending: command) }
            }
        }
    }

    /// Parameters that can find a Mac this phone shares no network with.
    ///
    /// `includePeerToPeer` is AWDL, the link AirDrop uses. It needs the Wi-Fi
    /// radio on and nothing else — no access point, no shared network, no
    /// pairing, no account — which is why it is the only one of the four routes
    /// that works when the phone is on no network at all. The radio has to be on
    /// regardless, since the phone cannot join the Mac's hosted network without
    /// it, so this costs nothing the product did not already require.
    private static var peerToPeer: NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }

    private func startBrowsing(sending command: ControlCommand) {
        let browser = NWBrowser(
            for: .bonjour(type: ControlChannel.serviceType, domain: nil),
            using: Self.peerToPeer
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, let first = results.first else { return }
            self.log.error("control: bonjour found a Mac")
            self.connect(to: first.endpoint, sending: command, using: Self.peerToPeer)
        }
        // Watched, because a denial is otherwise silent and reads exactly like
        // "there is no Mac here" — a permission nobody granted looking like a
        // product that does not work.
        browser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case let .waiting(error):
                self.log.error("control: browse waiting — \(String(describing: error), privacy: .public)")
                PhoneDiagnosticLog.shared.write("control: browse waiting — \(error)")
            case let .failed(error):
                self.log.error("control: browse failed — \(String(describing: error), privacy: .public)")
                PhoneDiagnosticLog.shared.write("control: browse failed — \(error)")
            default:
                break
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func dial(host: String, sending command: ControlCommand) {
        connect(
            to: NWEndpoint.hostPort(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: ControlChannel.port) ?? .any
            ),
            sending: command,
            remembering: host
        )
    }

    /// - Parameter parameters: peer-to-peer for a Bonjour result, plain TCP for
    ///   an address. A result found over AWDL has to be **dialled** over AWDL
    ///   too, or the connection looks for an IP path that, in the case this
    ///   exists for, does not exist. The address routes do not get it: they are
    ///   IP by definition, and a sweep is two hundred and fifty four
    ///   connections at once — not something to bring a peer-to-peer link up
    ///   for.
    private func connect(
        to endpoint: NWEndpoint,
        sending command: ControlCommand,
        remembering host: String? = nil,
        using parameters: NWParameters = .tcp
    ) {
        let connection = NWConnection(to: endpoint, using: parameters)
        connections.append(connection)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                connection.send(content: command.encoded, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error {
                        self.log.error("control: send failed — \(error.localizedDescription, privacy: .public)")
                        return
                    }
                    // LEARNED, from whichever route actually worked.
                    //
                    // This is what made route 2 dead code. Only `dial(host:)`
                    // passed a name, and the only name it ever succeeded with
                    // was the hosted gateway — which route 2 then skips, since
                    // route 1 already covers it. So "the last address that
                    // worked" could never hold the Mac's address on an ordinary
                    // network, which is the one place it would have helped. A
                    // Bonjour success knows the address; it simply was not
                    // asked for it.
                    self.remember(host ?? Self.address(of: connection))
                    self.log.error("control: delivered \(String(describing: command), privacy: .public) to \(String(describing: endpoint), privacy: .public)")
                    PhoneDiagnosticLog.shared.write("control: delivered \(command) to \(endpoint)")
                    self.finish(.delivered)
                })
            case .failed:
                // CANCELLED, not merely dropped. A sweep opens hundreds of
                // these and all but one of them fail; a failed NWConnection
                // left alone keeps a socket and a retry timer, and two hundred
                // of those is how an app gets killed for memory.
                connection.cancel()
            case let .waiting(error):
                // Only for the routes that were asked for by name: a sweep puts
                // hundreds of these in the log and says nothing. The one that
                // matters reads `EHOSTUNREACH`, which is what Local Network
                // permission denied looks like from here.
                if let host, host == ControlChannel.hostedGateway || host == self.lastKnownAddress {
                    self.log.error("control: \(host, privacy: .public) waiting — \(String(describing: error), privacy: .public)")
                }
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Keeps an address worth trying first next time.
    ///
    /// The hosted gateway is deliberately not kept: route 1 already dials it
    /// every time, so storing it only overwrites an address that was useful
    /// with one that adds nothing.
    private func remember(_ host: String?) {
        guard let host, host != ControlChannel.hostedGateway else { return }
        lastKnownAddress = host
    }

    /// The address a connection actually reached, for a route that was handed
    /// an endpoint rather than a name.
    private static func address(of connection: NWConnection) -> String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else {
            return nil
        }
        switch host {
        case let .ipv4(address):
            return "\(address)"
        case let .ipv6(address):
            // Scoped forms ("fe80::1%en0") are not dialable as written later,
            // and a link-local address is not stable across joins anyway.
            let text = "\(address)"
            return text.contains("%") ? nil : text
        case let .name(name, _):
            return name
        @unknown default:
            return nil
        }
    }

    private func finish(_ outcome: ControlOutcome) {
        timeout?.cancel()
        timeout = nil
        browser?.cancel()
        browser = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        let continuation = waiter
        waiter = nil
        continuation?.resume(returning: outcome)
    }
}
