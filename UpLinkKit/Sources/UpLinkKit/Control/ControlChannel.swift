import Foundation

/// The one thing the phone needs to say to a Mac that is not hosting yet.
///
/// **Why this exists at all.** The Mac raises its access point on its own when
/// it has no network to lose, which covers a car completely. It deliberately
/// does not when it *has* one — a laptop at a desk must never seize its own
/// Wi-Fi radio. That leaves one gap: at a desk, pressing Connect on the phone
/// has nothing to travel down, so nothing happens.
///
/// **Why over the ordinary network, and not a radio.** In exactly the situation
/// where this is needed — the Mac has a network — the phone is almost always on
/// that same network. So the request can travel the way anything else does, at
/// whatever range that network covers, with no second radio to fail. In a car,
/// where there is no shared network, this cannot be reached and does not need to
/// be: the Mac is already hosting by then.
///
/// **It carries commands and nothing else, by construction.** A command is one
/// byte. There is no length field, no payload and no framing, so traffic cannot
/// travel this way even by mistake, and there is no shape for it to grow into.
public enum ControlCommand: UInt8, Sendable, CaseIterable, Equatable {

    /// Start hosting the access point.
    case raiseAccessPoint = 0x01
    /// Stop hosting and give the Mac its own network back.
    ///
    /// The mirror of `raiseAccessPoint`, and it travels the same way — but it
    /// has to be sent while the phone is still ON the hosted network, because
    /// that network is the path. Leaving first would throw away the only route
    /// the message has.
    case lowerAccessPoint = 0x02

    public var encoded: Data { Data([rawValue]) }

    /// Decodes a received value, rejecting anything that is not exactly one
    /// known byte.
    ///
    /// Strict on length as well as value: accepting a longer write would make
    /// this a data path, which is the one thing it must never become.
    public static func decode(_ data: Data) -> ControlCommand? {
        guard data.count == 1 else { return nil }
        return ControlCommand(rawValue: data[data.startIndex])
    }
}

/// What became of a command the phone tried to send.
///
/// **Three answers, because two of them were being reported as one.** "Could
/// not reach the Mac" covered both a phone with no shared network at all — where
/// no route could ever have worked and none is needed, because the Mac raises
/// its own access point when it is alone — and a phone sitting on the same Wi-Fi
/// as the Mac with something in the way. Those call for opposite things from the
/// person holding the phone: wait, or go and look at a setting. Collapsing them
/// left the screen saying nothing useful in either case.
public enum ControlOutcome: Equatable, Sendable {

    /// The Mac took the command.
    case delivered

    /// This phone has no local network, so there is nothing to send over.
    ///
    /// Normal, and the case the product is built for: in a car the phone is on
    /// cellular alone and the Mac, having no network of its own, is already
    /// hosting unasked. Nothing is wrong and nothing needs doing.
    case noSharedNetwork

    /// There is a network, and nothing on it answered.
    ///
    /// Either the Mac is not on it, or something is in the way — most often
    /// Local Network permission, which iOS denies *silently*, and which is the
    /// one thing here a person can actually fix.
    case noAnswer

    public var delivered: Bool { self == .delivered }
}

public enum ControlChannel {

    /// The port the Mac listens on for commands.
    ///
    /// **Fixed, so the phone can reach it without discovery.** Bonjour needs
    /// Local Network permission on iOS, and a denial is silent — the browse
    /// simply never returns a result, which is indistinguishable from there
    /// being no Mac. Anything that must be reliable cannot have that as its
    /// only route.
    ///
    /// With a known port there are two more, both permission-free: the access
    /// point's gateway, which is where the Mac always is while it is hosting,
    /// and the address the phone last reached it on.
    public static let port: UInt16 = 50506

    /// Where the Mac always is on the network it hosts.
    ///
    /// macOS gives `bridge100` the first address in the shared subnet, so a
    /// phone that has joined can reach the Mac without discovering anything.
    /// This is the route that makes *stopping* dependable: the phone is on that
    /// network by definition at the moment it wants to stop.
    public static let hostedGateway = "192.168.2.1"

    /// Advertised by the Mac, browsed for by the phone.
    ///
    /// Deliberately **not** `UpLinkIdentifiers.bonjourServiceType`. That one
    /// runs the other way — the phone advertises it and the Mac browses — and
    /// sharing a type between two services pointing in opposite directions is
    /// how a device ends up answering itself.
    public static let serviceType = "_uplinkctl._tcp"
}
