import Foundation

/// This phone's own IPv4 address on the Wi-Fi it has joined, if it has joined
/// one.
///
/// **Asked because "no route answered" meant two opposite things.** With the
/// phone on cellular alone there is no local network, so no message to the Mac
/// could ever arrive and none needs to: the Mac is by then alone too, and raises
/// its access point by itself. With the phone on the same Wi-Fi as the Mac, the
/// same silence means something is in the way and there is something to do about
/// it. The screen could not tell the two apart, so it said nothing useful in
/// either case.
///
/// It is also what makes a sweep possible at all: the addresses worth trying are
/// the ones on this phone's own subnet.
enum LocalInterface {

    /// `en0` is Wi-Fi on every iPhone. Not a guess to make elsewhere, but on
    /// this platform it is fixed, and the alternative — asking
    /// `NWPathMonitor` — reports *that* Wi-Fi is up without saying which
    /// address, which is the part needed here.
    static let wifiName = "en0"

    struct Address: Equatable {
        let ip: String
        let netmask: String
    }

    /// The Wi-Fi interface's IPv4 address and mask, or nil if it has none.
    ///
    /// A phone on cellular alone has no `en0` address, which is precisely the
    /// distinction being drawn.
    static func wifiIPv4() -> Address? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let rawAddress = interface.pointee.ifa_addr,
                  rawAddress.pointee.sa_family == UInt8(AF_INET),
                  let rawMask = interface.pointee.ifa_netmask,
                  String(cString: interface.pointee.ifa_name) == wifiName
            else { continue }

            // Up and running, not merely configured. A stale address on a
            // downed interface would produce a sweep of a network this phone is
            // not on — pure delay in front of a button someone is waiting on.
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else {
                continue
            }

            guard let ip = presentation(rawAddress), let netmask = presentation(rawMask) else {
                continue
            }
            return Address(ip: ip, netmask: netmask)
        }
        return nil
    }

    private static func presentation(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var text = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let converted = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
            var raw = pointer.pointee.sin_addr
            return text.withUnsafeMutableBytes { buffer in
                inet_ntop(
                    AF_INET, &raw,
                    buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                    socklen_t(INET_ADDRSTRLEN)
                )
            }
        }
        guard converted != nil, let end = text.firstIndex(of: 0) else { return nil }
        return String(decoding: text[..<end], as: UTF8.self)
    }
}
