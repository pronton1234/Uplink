import Foundation

/// A client of the network the Mac hosts, as `bootpd` recorded it.
///
/// **This is how the Mac finds the phone, and it is deliberately not Bonjour.**
/// The Mac is the DHCP server for its own access point, so it already knows
/// every address it handed out — no browsing, no service resolution, no local
/// network permission prompt, and nothing that has to survive a radio change.
/// `/var/db/dhcpd_leases` is world-readable and updated as clients join.
public struct DHCPLease: Sendable, Equatable {

    public static let path = "/var/db/dhcpd_leases"

    public let name: String?
    public let address: String
    public let hardwareAddress: String?
    /// Lease timestamp as `bootpd` wrote it, used only to order entries.
    public let lease: UInt64?

    /// Parses the whole file.
    ///
    /// The format is brace-delimited records of `key=value` lines. Anything
    /// without an address is skipped rather than yielding a blank one: an empty
    /// address is a dial to nowhere, and nowhere takes the full connect timeout
    /// to fail.
    public static func parse(_ contents: String) -> [DHCPLease] {
        var leases: [DHCPLease] = []
        var fields: [String: String] = [:]
        var inRecord = false

        for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" { inRecord = true; fields = [:]; continue }
            if line == "}" {
                if inRecord, let address = fields["ip_address"], !address.isEmpty {
                    leases.append(DHCPLease(
                        name: fields["name"],
                        address: address,
                        hardwareAddress: fields["hw_address"],
                        lease: fields["lease"].flatMap(Self.parseHex)
                    ))
                }
                inRecord = false
                continue
            }
            guard inRecord, let separator = line.firstIndex(of: "=") else { continue }
            fields[String(line[line.startIndex ..< separator])] =
                String(line[line.index(after: separator)...])
        }
        return leases
    }

    /// The most recently issued lease, or nil if there are none.
    ///
    /// The file outlives the network, so an entry from a previous session reads
    /// exactly like a live one and nothing here can tell them apart. Newest is
    /// the best guess this file supports; the dial is what actually confirms it.
    public static func mostRecent(in contents: String) -> DHCPLease? {
        parse(contents).max { ($0.lease ?? 0) < ($1.lease ?? 0) }
    }

    /// The paired phone's lease if one is recognisable, otherwise the newest.
    ///
    /// **This file is not scoped to our access point.** `/var/db/dhcpd_leases`
    /// lists every client `bootpd` has ever served on this Mac, so taking the
    /// newest of all of them means any other device that joined more recently —
    /// a second phone, a tablet, a laptop brought onto the hotspot — becomes
    /// the announced peer, and the Mac then dials an address that never answers
    /// while the paired phone sits unreached on the same network.
    ///
    /// The name is a hint the client supplies, not a guarantee, so a failure to
    /// match falls back to the newest rather than refusing to announce at all:
    /// a best guess beats silence, and the dial is what actually confirms it.
    public static func mostRecent(in contents: String, preferringName name: String) -> DHCPLease? {
        let all = parse(contents)
        let wanted = name.lowercased()

        // Either direction of containment: the phone reports "iPhone" while the
        // paired record may hold "Pranit's iPhone", and vice versa.
        let matching = all.filter {
            guard let leaseName = $0.name?.lowercased(), !leaseName.isEmpty else { return false }
            return wanted.contains(leaseName) || leaseName.contains(wanted)
        }
        let pool = matching.isEmpty ? all : matching
        return pool.max { ($0.lease ?? 0) < ($1.lease ?? 0) }
    }

    private static func parseHex(_ value: String) -> UInt64? {
        let digits = value.hasPrefix("0x") ? String(value.dropFirst(2)) : value
        return UInt64(digits, radix: 16)
    }
}
