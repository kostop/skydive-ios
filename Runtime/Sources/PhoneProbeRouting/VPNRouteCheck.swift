import Darwin
import Foundation
import PhoneProbeCore

public enum VPNRouteStatus: String, Codable, Sendable {
    case direct, tunnel, localAddress, otherInterface, unavailable
}

/// Probe the peer without sending data. A VPN's existence alone is not a route:
/// the source chosen for this destination must belong to the selected tunnel.
public enum VPNRouteCheck {
    public struct Selection: Sendable, Equatable {
        let status: VPNRouteStatus
        let index: UInt32

        init(_ status: VPNRouteStatus, index: UInt32 = 0) {
            self.status = status
            self.index = index
        }
    }

    struct Interface {
        let name: String
        let index: UInt32
        let address: UInt32
    }

    public static func selection(for route: ConnectionRoute) -> Selection {
        guard route.mode != .direct else { return Selection(.direct) }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(49152).bigEndian
        guard route.peerHost.withCString({ inet_pton(AF_INET, $0, &destination.sin_addr) }) == 1 else {
            return Selection(.unavailable)
        }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return Selection(.unavailable) }
        defer { freeifaddrs(head) }
        var cursor = head
        var interfaces = [Interface]()
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            if ip == destination.sin_addr.s_addr { return Selection(.localAddress) }
            guard item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let index = if_nametoindex(item.pointee.ifa_name)
            guard index != 0 else { continue }
            interfaces.append(Interface(name: String(cString: item.pointee.ifa_name), index: index, address: ip))
        }
        return select(interfaces, localVPN: route.mode == .localVPN) { sourceAddress(destination, interface: $0) }
    }

    static func select(_ interfaces: [Interface], localVPN: Bool, source: (UInt32) -> UInt32?) -> Selection {
        guard let unbound = source(0) else { return Selection(.unavailable) }
        let cellular = interfaces.contains { $0.address == unbound && $0.name.hasPrefix("pdp_ip") }
        var selected: UInt32 = 0
        for interface in interfaces where interface.name.hasPrefix("utun") {
            // Only a cellular default route may be replaced by an explicit
            // peer-specific lookup. Never redirect an unrelated LAN route.
            guard interface.address == unbound || (localVPN && cellular),
                  source(interface.index) == interface.address else { continue }
            guard selected == 0 || selected == interface.index else { return Selection(.otherInterface) }
            selected = interface.index
        }
        return selected == 0 ? Selection(.otherInterface) : Selection(.tunnel, index: selected)
    }

    private static func sourceAddress(_ peer: sockaddr_in, interface: UInt32) -> UInt32? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var index = interface
        if index != 0, setsockopt(descriptor, IPPROTO_IP, IP_BOUND_IF, &index,
                                  socklen_t(MemoryLayout<UInt32>.size)) != 0 { return nil }
        var destination = peer
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return found == 0 ? source.sin_addr.s_addr : nil
    }
}
