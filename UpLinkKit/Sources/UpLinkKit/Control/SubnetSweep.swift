import Foundation

/// Which addresses to try when the Mac's address is unknown and Bonjour is not
/// answering.
///
/// **Why a sweep exists at all.** Discovery was the only route that could find
/// a Mac whose address had never been learned, and it is the least dependable
/// thing in the system: iOS gates it behind Local Network permission, a denial
/// is silent, and plenty of ordinary networks — offices, guest Wi-Fi — filter
/// multicast DNS while forwarding unicast perfectly well. On those networks the
/// Mac is right there and reachable, and the phone concluded there was no Mac.
///
/// A control listener on a **fixed** port makes the alternative possible: try
/// the addresses, rather than ask who is there. Two hundred and fifty four TCP
/// connects on a local network complete in about a second, and every one of them
/// is a connect the phone would have made anyway had it known the address.
///
/// **Nearest first, because DHCP is not random.** A phone and a Mac joining the
/// same network get addresses from the same pool, usually close together. That
/// ordering has no effect on correctness and a large one on how quickly the
/// answer arrives.
public enum SubnetSweep {

    /// The most addresses ever tried.
    ///
    /// One `/24`. Anything wider is not a home or office network the two devices
    /// are sharing, and sweeping it would be both slow and rude.
    public static let maxHosts = 254

    /// Addresses to try, nearest to `address` first, excluding `address` itself
    /// and the network and broadcast addresses.
    ///
    /// Returns empty for anything that is not a usable IPv4 unicast subnet —
    /// a malformed address, a mask with holes in it, or a `/31` and narrower
    /// with no hosts to speak of.
    public static func candidates(address: String, netmask: String) -> [String] {
        guard let host = packed(address), let mask = packed(netmask), isContiguous(mask) else {
            return []
        }

        // Clamped to a /24 around the phone, whatever the mask says. A /16 is
        // 65,534 connects; the Mac is not going to be at a random one of them,
        // and trying would be a scan rather than a lookup.
        let effectiveMask = max(mask, 0xFFFF_FF00)
        let network = host & effectiveMask
        let broadcast = network | ~effectiveMask
        guard broadcast > network + 1 else { return [] }

        let hosts = (network + 1)...(broadcast - 1)
        return hosts
            .filter { $0 != host }
            .sorted { distance($0, host) < distance($1, host) }
            .prefix(maxHosts)
            .map(dotted)
    }

    // MARK: -

    private static func distance(_ a: UInt32, _ b: UInt32) -> UInt32 { a > b ? a - b : b - a }

    /// A mask has to be a run of ones then a run of zeroes. Anything else is not
    /// a netmask, and treating it as one produces a range that is not a subnet.
    private static func isContiguous(_ mask: UInt32) -> Bool {
        let inverted = ~mask
        return inverted & (inverted &+ 1) == 0
    }

    private static func packed(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let byte = UInt8(part) else { return nil }
            value = value << 8 | UInt32(byte)
        }
        return value
    }

    private static func dotted(_ value: UInt32) -> String {
        "\(value >> 24 & 0xFF).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }
}
