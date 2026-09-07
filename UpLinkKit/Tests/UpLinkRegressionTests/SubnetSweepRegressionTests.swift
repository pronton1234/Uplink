import Testing
@testable import UpLinkKit

/// The sweep exists because discovery is not dependable: Local Network
/// permission can be denied silently, and many networks filter multicast DNS
/// while forwarding unicast fine. These tests pin the properties that make it a
/// lookup rather than a scan.
@Suite("Subnet sweep")
struct SubnetSweepRegressionTests {

    @Test("a /24 yields every other host and nothing else")
    func ordinaryTwentyFour() {
        let found = SubnetSweep.candidates(address: "192.168.1.50", netmask: "255.255.255.0")
        #expect(found.count == 253)
        #expect(!found.contains("192.168.1.50"))   // itself
        #expect(!found.contains("192.168.1.0"))    // network
        #expect(!found.contains("192.168.1.255"))  // broadcast
        #expect(found.contains("192.168.1.1"))
        #expect(found.contains("192.168.1.254"))
    }

    @Test("nearest addresses come first, because DHCP hands out neighbours")
    func nearestFirst() {
        let found = SubnetSweep.candidates(address: "192.168.1.50", netmask: "255.255.255.0")
        #expect(found.prefix(2).sorted() == ["192.168.1.49", "192.168.1.51"])
    }

    /// A /16 is 65,534 connects. Trying them would be a scan, would take
    /// minutes, and would not find a Mac any sooner: the two devices got their
    /// addresses from the same pool.
    @Test("a wide mask is clamped to one /24 around this device")
    func wideMaskIsClamped() {
        let found = SubnetSweep.candidates(address: "10.0.7.20", netmask: "255.255.0.0")
        #expect(found.count <= SubnetSweep.maxHosts)
        #expect(found.allSatisfy { $0.hasPrefix("10.0.7.") })
    }

    @Test("a mask narrower than a /24 stays narrow")
    func narrowMaskIsRespected() {
        let found = SubnetSweep.candidates(address: "192.168.1.66", netmask: "255.255.255.192")
        #expect(found.count == 61)
        #expect(found.allSatisfy { $0 != "192.168.1.64" && $0 != "192.168.1.127" })
        #expect(!found.contains("192.168.1.130"))
    }

    /// Nothing is a safer answer than a wrong range: a sweep of addresses that
    /// are not on this network is pure delay in front of a button someone is
    /// waiting on.
    @Test("nonsense in, nothing out")
    func rejectsNonsense() {
        #expect(SubnetSweep.candidates(address: "not.an.ip", netmask: "255.255.255.0").isEmpty)
        #expect(SubnetSweep.candidates(address: "192.168.1.1", netmask: "255.0.255.0").isEmpty)
        #expect(SubnetSweep.candidates(address: "192.168.1.1", netmask: "255.255.255.254").isEmpty)
        #expect(SubnetSweep.candidates(address: "192.168.1.1", netmask: "255.255.255.255").isEmpty)
        #expect(SubnetSweep.candidates(address: "192.168.1.999", netmask: "255.255.255.0").isEmpty)
    }

    /// The network the Mac hosts. Sweeping it must still work — that is the
    /// path Stop travels — even though the gateway is tried directly as well.
    @Test("the hosted network sweeps normally")
    func hostedNetwork() {
        let found = SubnetSweep.candidates(address: "192.168.2.5", netmask: "255.255.255.0")
        #expect(found.first == "192.168.2.4" || found.first == "192.168.2.6")
        #expect(found.contains(ControlChannel.hostedGateway))
    }
}
