import Foundation
import Network
import UpLinkKit
import OSLog

/// Asks the Mac to start hosting, over the network the two already share.
///
/// **Only needed at a desk.** In a car the Mac has no network of its own and
/// raises its access point unasked, so by the time anyone presses Connect it is
/// already hosting and this finds nothing — correctly, and at no cost.
///
/// At a desk the Mac deliberately will not host on its own, because seizing its
/// own Wi-Fi radio unasked would be wrong. A person pressing Connect is exactly
/// the case where taking it *is* right, and this is how that request travels:
/// over the ordinary network, at whatever range it covers, with no second radio
/// and nothing to pair.
///
/// **Best effort, never a gate.** A failure here means the Mac could not be
/// reached — which is the normal state in a car — so the caller carries on and
/// joins regardless.
final class ControlClient: NSObject, @unchecked Sendable {

    private let log = Logger(subsystem: UpLinkIdentifiers.logSubsystem, category: "control")
    private let queue = DispatchQueue(label: "com.uplink.app.control")

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var waiter: CheckedContinuation<Bool, Never>?
    private var timeout: DispatchWorkItem?

    /// Sends one command, returning whether it was delivered.
    ///
    /// Short by design. This runs in front of a join the user is waiting on, so
    /// a Mac that cannot be found must cost a few seconds, not the whole
    /// attempt.
    func send(_ command: ControlCommand, timeoutSeconds: TimeInterval = 4) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard waiter == nil else { return continuation.resume(returning: false) }
                waiter = continuation

                let work = DispatchWorkItem { [self] in finish(false) }
                timeout = work
                queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)

                let browser = NWBrowser(
                    for: .bonjour(type: ControlChannel.serviceType, domain: nil), using: .tcp
                )
                browser.browseResultsChangedHandler = { [weak self] results, _ in
                    guard let self, let first = results.first else { return }
                    self.connect(to: first.endpoint, sending: command)
                }
                browser.start(queue: queue)
                self.browser = browser
            }
        }
    }

    private func connect(to endpoint: NWEndpoint, sending command: ControlCommand) {
        guard connection == nil else { return }
        let connection = NWConnection(to: endpoint, using: .tcp)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                connection.send(content: command.encoded, completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.log.error("control: send failed — \(error.localizedDescription, privacy: .public)")
                        self?.finish(false)
                    } else {
                        self?.log.error("control: asked the Mac to host")
                        self?.finish(true)
                    }
                })
            case .failed, .cancelled:
                self.finish(false)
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
        connection?.cancel()
        connection = nil
        let continuation = waiter
        waiter = nil
        continuation?.resume(returning: delivered)
    }
}
