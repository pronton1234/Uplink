import Foundation
import Network
import UpLinkKit
import OSLog

/// Asks the Mac to start or stop hosting, over the network the two share.
///
/// **Three routes, raced, because one was not dependable.** Bonjour discovery
/// needs Local Network permission on iOS, and a denial is *silent* — the browse
/// simply never returns a result, which from here is indistinguishable from
/// there being no Mac at all. Anything that has to be reliable cannot have that
/// as its only path.
///
/// So all three are tried at once and the first to answer wins:
///
/// 1. **The hosted gateway.** While the Mac is hosting it is always at
///    `192.168.2.1`, and the phone is on that network by definition at the
///    moment it wants to *stop*. No discovery, no permission.
/// 2. **The last address that worked.** Remembered across launches, so a desk
///    that worked once keeps working.
/// 3. **Bonjour.** The only route that finds a Mac whose address is unknown,
///    and the one that needs permission.
///
/// **Best effort, never a gate.** Failing to reach the Mac is the normal case in
/// a car, where it is already hosting unasked, so the caller carries on.
final class ControlClient: NSObject, @unchecked Sendable {

    private let log = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "control")
    private let queue = DispatchQueue(label: "com.uplink.app.control")
    private static let lastAddressKey = "UpLinkLastControlAddress"

    private var browser: NWBrowser?
    private var connections: [NWConnection] = []
    private var waiter: CheckedContinuation<Bool, Never>?
    private var timeout: DispatchWorkItem?

    /// The address the Mac last answered on, if any.
    private var lastKnownAddress: String? {
        get { UserDefaults.standard.string(forKey: Self.lastAddressKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastAddressKey) }
    }

    /// Sends one command, returning whether it was delivered.
    ///
    /// - Parameter timeoutSeconds: bounded because this sits in front of an
    ///   action the user is waiting on. The direct routes answer in
    ///   milliseconds when they work; the budget is really for Bonjour.
    func send(_ command: ControlCommand, timeoutSeconds: TimeInterval = 8) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard waiter == nil else { return continuation.resume(returning: false) }
                waiter = continuation

                let work = DispatchWorkItem { [self] in
                    log.error("control: no route to the Mac answered")
                    PhoneDiagnosticLog.shared.write("control: no route to the Mac answered")
                    finish(false)
                }
                timeout = work
                queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)

                // Route 1 and 2: no discovery, no permission, usually instant.
                dial(host: ControlChannel.hostedGateway, sending: command)
                if let remembered = lastKnownAddress, remembered != ControlChannel.hostedGateway {
                    dial(host: remembered, sending: command)
                }

                // Route 3: the only one that can find an unknown address.
                startBrowsing(sending: command)
            }
        }
    }

    // MARK: On the control queue

    private func startBrowsing(sending command: ControlCommand) {
        let browser = NWBrowser(
            for: .bonjour(type: ControlChannel.serviceType, domain: nil), using: .tcp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, let first = results.first else { return }
            self.log.error("control: bonjour found a Mac")
            self.connect(to: first.endpoint, sending: command)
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

    private func connect(
        to endpoint: NWEndpoint, sending command: ControlCommand, remembering host: String? = nil
    ) {
        let connection = NWConnection(to: endpoint, using: .tcp)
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
                    // Remembered only on success, so a route that never worked
                    // is not tried first forever.
                    if let host { self.lastKnownAddress = host }
                    self.log.error("control: delivered \(String(describing: command), privacy: .public)")
                    PhoneDiagnosticLog.shared.write("control: delivered \(command)")
                    self.finish(true)
                })
            case .failed, .cancelled:
                // One route failing says nothing: the others are still running,
                // and the timeout is what decides.
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func finish(_ delivered: Bool) {
        timeout?.cancel()
        timeout = nil
        browser?.cancel()
        browser = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        let continuation = waiter
        waiter = nil
        continuation?.resume(returning: delivered)
    }
}
