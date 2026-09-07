import Foundation
import Network
import UpLinkKit
import OSLog

/// Lets the phone ask this Mac to start hosting, over the network they share.
///
/// **The gap this fills.** The Mac raises its access point by itself when it has
/// no network to lose, which covers a car completely. It deliberately does not
/// when it has one, because a laptop at a desk must never seize its own Wi-Fi
/// radio. So at a desk, pressing Connect on the phone had nothing to travel
/// down and nothing happened — the phone waited for a network that was never
/// going to appear.
///
/// **Why the ordinary network is the right carrier.** This is only ever needed
/// when the Mac *has* a network, and in that situation the phone is almost
/// always on it too. So the request travels the way everything else does, at
/// whatever range that network covers, with no second radio to fail and nothing
/// to pair. In a car it cannot be reached and does not need to be: the Mac is
/// hosting by then.
///
/// Everything `Network` touches stays on this object's own queue; only the
/// decoded command crosses to the main actor.
final class ControlListener: NSObject, @unchecked Sendable {

    private let log = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "control")
    private let queue = DispatchQueue(label: "com.uplink.app.control")

    private var listener: NWListener?
    private let onCommand: @Sendable @MainActor (ControlCommand) -> Void

    init(onCommand: @escaping @Sendable @MainActor (ControlCommand) -> Void) {
        self.onCommand = onCommand
    }

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                // A FIXED port, and also advertised by name.
                //
                // Bonjour alone was not dependable enough: browsing needs Local
                // Network permission on iOS and a denial is silent, so the
                // phone could not tell "no Mac here" from "not allowed to
                // look". A known port gives it two routes that need no
                // discovery at all — the gateway of the network we host, and
                // whatever address it last reached us on.
                // PEER TO PEER, so a phone that is on no network at all can
                // still reach this Mac.
                //
                // This is the gap that made "press the button and it hosts"
                // impossible at a desk. Every other route needs the two devices
                // to already share a network: the hosted gateway, the remembered
                // address and the subnet sweep are all IP, and ordinary Bonjour
                // rides the same link. With the Mac on its own Wi-Fi and the
                // phone on none, there was no medium, and no amount of retrying
                // creates one.
                //
                // `includePeerToPeer` is AWDL — the link AirDrop uses. It needs
                // the Wi-Fi radio on and nothing else: no access point, no
                // shared network, no pairing, no account, no second radio. The
                // radio has to be on regardless, because the phone cannot join
                // the network this Mac raises without it, so this asks for
                // nothing the product did not already require.
                //
                // It was rejected once as a *data* bearer, on the grounds that
                // its range through a car boot is unmeasured and this repository
                // has recorded an AWDL link dying inside a minute at zero
                // active sockets. Both objections are about carrying a session.
                // This carries one byte and closes, at the range of somebody
                // pressing a button, and in a car it is not needed at all — the
                // Mac has no network there and raises its access point unasked.
                let parameters = NWParameters.tcp
                parameters.includePeerToPeer = true

                let listener = try NWListener(
                    using: parameters,
                    on: NWEndpoint.Port(rawValue: ControlChannel.port) ?? .any
                )
                listener.service = NWListener.Service(
                    name: Host.current().localizedName ?? "UpLink Mac",
                    type: ControlChannel.serviceType
                )
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case let .failed(error):
                        self?.log.error("control listener failed: \(error.localizedDescription, privacy: .public)")
                        self?.restart()
                    case let .waiting(error):
                        // Said out loud. A listener stuck waiting — the port
                        // taken, most often — accepts nothing while looking
                        // exactly like one that is up, and the phone's side
                        // reads that as "no Mac here".
                        self?.log.error("control listener waiting: \(error.localizedDescription, privacy: .public)")
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
                self.listener = listener
                log.error("control listener up, advertising \(ControlChannel.serviceType, privacy: .public)")
            } catch {
                log.error("control listener could not start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Rebuilt rather than left dead. The Mac's network changes under this —
    /// most of all when the access point goes up and down — and a listener that
    /// died with it would leave the phone unable to ask again.
    private func restart() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            queue.asyncAfter(deadline: .now() + 2) { [self] in start() }
        }
    }

    private func accept(_ connection: NWConnection) {
        // READ ONLY ONCE THE CONNECTION IS READY, and this is why the channel
        // was intermittent.
        //
        // `receive` was called immediately after `start`, before the connection
        // had finished coming up. Network.framework does not owe you a delivery
        // for a read armed against a connection that is not ready yet, so the
        // byte arrived, the connection was accepted, and the command was simply
        // never seen. Sometimes it was ready quickly enough and it worked —
        // which is exactly the shape reported: it works, then it does not.
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.read(from: connection)
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// One byte, once.
    ///
    /// Anything longer is refused rather than read in a loop: a control channel
    /// that keeps reading is a data path with extra steps.
    private func read(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, _, error in
            defer { connection.cancel() }
            guard let self else { return }
            if let error {
                self.log.error("control: read failed — \(error.localizedDescription, privacy: .public)")
                return
            }
            guard let data, let command = ControlCommand.decode(data) else {
                self.log.error("control: refused a write that was not a command")
                return
            }
            self.log.error("control: \(String(describing: command), privacy: .public)")
            let handler = self.onCommand
            Task { @MainActor in handler(command) }
        }
    }
}
