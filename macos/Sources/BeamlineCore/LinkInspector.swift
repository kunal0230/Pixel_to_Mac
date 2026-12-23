import Foundation
import Darwin
import SystemConfiguration
import CoreWLAN

public enum LinkInspector {
    /// Returns active local IPv4/IPv6 addresses with classified link types.
    public static func localInterfaces() -> [LocalInterfaceInfo] {
        var results: [LocalInterfaceInfo] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return results }
        defer { freeifaddrs(first) }

        let hardwareTypes = scInterfaceKinds()
        let wifiSpeed = currentWiFiSpeedHint()
        let wifiName = CWWiFiClient.shared().interface()?.interfaceName ?? "en0"

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let ifa = current.pointee
            defer { ptr = ifa.ifa_next }
            guard let nameCStr = ifa.ifa_name, let addr = ifa.ifa_addr else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            let name = String(cString: nameCStr)
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            // Skip utun/llw/anpi/gif/stf noise
            if name.hasPrefix("utun") || name.hasPrefix("gif") || name.hasPrefix("stf") ||
                name.hasPrefix("llw") || name.hasPrefix("anpi") || name.hasPrefix("p2p") {
                continue
            }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let addrLen: socklen_t = family == AF_INET
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(addr, addrLen, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: hostBuf)
            let isIPv6 = (family == AF_INET6)

            // Skip non-link-local/ULA noise on awdl0? Actually keep fe80 on bridge0 and awdl0.
            let kind = hardwareTypes[name]
            let linkType = classify(interfaceName: name, scKind: kind, wifiInterfaceName: wifiName)

            // Keep IPv4 always; keep IPv6 link-local only for bridge0/awdl0 or globally routable addresses.
            if isIPv6 {
                let lower = ip.lowercased()
                if lower.hasPrefix("fe80:") && linkType != .thunderbolt && linkType != .peerToPeerWiFi && linkType != .wiredEthernet {
                    continue
                }
            }

            let speedHint: String?
            if name == wifiName {
                speedHint = wifiSpeed
            } else if linkType == .thunderbolt {
                speedHint = "Up to 40 Gbps (Thunderbolt/USB4 Bridge)"
            } else if linkType == .wiredEthernet {
                speedHint = "Wired USB / Ethernet"
            } else if linkType == .peerToPeerWiFi {
                speedHint = "Direct Wi-Fi Peer-to-Peer"
            } else {
                speedHint = nil
            }

            results.append(LocalInterfaceInfo(
                name: name,
                address: ip,
                isIPv6: isIPv6,
                linkType: linkType,
                description: kind?.localizedName ?? linkType.displayName,
                speedHint: speedHint
            ))
        }

        // Deduplicate & sort wired-first
        var seen = Set<String>()
        return results
            .filter { seen.insert($0.id).inserted }
            .sorted { a, b in
                if a.linkType.priority != b.linkType.priority {
                    return a.linkType.priority > b.linkType.priority
                }
                if a.isIPv6 != b.isIPv6 { return !a.isIPv6 }
                return a.address < b.address
            }
    }

    public static func preferredBroadcastAddresses() -> [String] {
        var targets = Set<String>(["255.255.255.255"])
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return Array(targets) }
        defer { freeifaddrs(first) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let ifa = current.pointee
            defer { ptr = ifa.ifa_next }
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, (flags & IFF_BROADCAST) != 0 else { continue }
            guard let dst = ifa.ifa_dstaddr, dst.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(dst, socklen_t(MemoryLayout<sockaddr_in>.size), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: buf)
                if !ip.isEmpty && ip != "0.0.0.0" {
                    targets.insert(ip)
                }
            }
        }
        return Array(targets)
    }

    public static func classify(interfaceName: String?, remoteHost: String? = nil) -> LinkType {
        if let host = remoteHost?.lowercased() {
            if host == "127.0.0.1" || host == "::1" || host == "localhost" {
                return .usbADB
            }
        }
        guard let name = interfaceName, !name.isEmpty else {
            if let host = remoteHost {
                if host.hasPrefix("169.254.") {
                    // Typically Thunderbolt Bridge or direct link-local Ethernet
                    return .thunderbolt
                }
            }
            return .manual
        }
        let kinds = scInterfaceKinds()
        let wifiName = CWWiFiClient.shared().interface()?.interfaceName ?? "en0"
        return classify(interfaceName: name, scKind: kinds[name], wifiInterfaceName: wifiName)
    }

    public static func inferInterface(forRemoteHost host: String) -> String? {
        if let pct = host.firstIndex(of: "%") {
            return String(host[host.index(after: pct)...])
        }
        if host == "127.0.0.1" || host == "::1" {
            return "lo0"
        }
        // Check subnet match against active local IPv4 interfaces
        guard let targetAddr = ipv4ToUInt32(host) else { return nil }
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let ifa = current.pointee
            defer { ptr = ifa.ifa_next }
            guard let nameCStr = ifa.ifa_name,
                  let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = ifa.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let localIP = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if (localIP & netmask) == (targetAddr & netmask) && netmask != 0 {
                return String(cString: nameCStr)
            }
        }
        return nil
    }

    public static func interfaceName(forLocalAddress address: String) -> String? {
        let clean = address.components(separatedBy: "%").first ?? address
        if clean == "127.0.0.1" || clean == "::1" { return "lo0" }
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let ifa = current.pointee
            defer { ptr = ifa.ifa_next }
            guard let nameCStr = ifa.ifa_name, let addr = ifa.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len: socklen_t = family == AF_INET ? socklen_t(MemoryLayout<sockaddr_in>.size) : socklen_t(MemoryLayout<sockaddr_in6>.size)
            if getnameinfo(addr, len, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: buf).components(separatedBy: "%").first ?? ""
                if ip == clean {
                    return String(cString: nameCStr)
                }
            }
        }
        return nil
    }

    public static func hardwareModelName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let hwModel = String(cString: model)

        var brandSize = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &brandSize, nil, 0)
        var brand = [CChar](repeating: 0, count: max(brandSize, 1))
        sysctlbyname("machdep.cpu.brand_string", &brand, &brandSize, nil, 0)
        let cpuBrand = String(decoding: brand.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)

        if hwModel.hasPrefix("Mac14,") || hwModel.hasPrefix("Mac15,") || hwModel.hasPrefix("Mac16,") || hwModel.hasPrefix("Mac17,") {
            return "MacBook (\(cpuBrand))"
        }
        if hwModel.hasPrefix("MacBookAir") {
            return "MacBook Air (\(cpuBrand))"
        }
        return cpuBrand.isEmpty ? hwModel : "Mac (\(cpuBrand))"
    }

    public static func localHostDisplayName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
    }

    public static func isThunderboltBridgeActive() -> Bool {
        localInterfaces().contains { $0.linkType == .thunderbolt }
    }

    // MARK: - Helpers

    private struct SCKind {
        var type: String
        var localizedName: String
    }

    private static func scInterfaceKinds() -> [String: SCKind] {
        var map: [String: SCKind] = [:]
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return map }
        for iface in list {
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String? else { continue }
            let type = (SCNetworkInterfaceGetInterfaceType(iface) as String?) ?? ""
            let name = (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?) ?? bsd
            map[bsd] = SCKind(type: type, localizedName: name)
        }
        return map
    }

    private static func classify(interfaceName: String, scKind: SCKind?, wifiInterfaceName: String) -> LinkType {
        let lower = interfaceName.lowercased()
        if lower.hasPrefix("bridge") {
            return .thunderbolt
        }
        if lower.hasPrefix("awdl") {
            return .peerToPeerWiFi
        }
        if lower == "lo0" {
            return .usbADB
        }
        if let kind = scKind {
            let nameLower = kind.localizedName.lowercased()
            if nameLower.contains("thunderbolt") {
                return .thunderbolt
            }
            if kind.type == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                return .wifi
            }
            if kind.type == (kSCNetworkInterfaceTypeEthernet as String) {
                return .wiredEthernet
            }
        }
        if lower == wifiInterfaceName.lowercased() {
            return .wifi
        }
        if lower.hasPrefix("en") {
            return .wiredEthernet
        }
        return .manual
    }

    private static func currentWiFiSpeedHint() -> String? {
        guard let iface = CWWiFiClient.shared().interface() else { return nil }
        let tx = iface.transmitRate()
        guard tx > 0 else { return nil }
        return String(format: "Wi-Fi %.0f Mbps link", tx)
    }

    private static func ipv4ToUInt32(_ ip: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }
}
