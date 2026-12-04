import Foundation
import SystemConfiguration

enum NetworkInfo {
    struct Address: Hashable {
        let interface: String
        let ip: String
    }

    /// IPv4 addresses a tablet on the same network could reach, best candidates first.
    static func ipv4Addresses() -> [Address] {
        var result: [Address] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let ifa = entry.pointee
            cursor = ifa.ifa_next
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            if ["utun", "awdl", "llw", "ipsec", "gif", "stf", "anpi", "ap"].contains(where: { name.hasPrefix($0) }) { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            result.append(Address(interface: name, ip: ip))
        }

        func rank(_ iface: String) -> Int {
            if iface == "en0" { return 0 }
            if iface.hasPrefix("en") { return 1 }
            if iface.hasPrefix("bridge") { return 2 }
            return 3
        }
        return result.sorted { (rank($0.interface), $0.interface) < (rank($1.interface), $1.interface) }
    }

    /// The user-visible computer name, e.g. "Sam's MacBook Pro".
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    /// Bonjour host name without ".local", e.g. "Sams-MacBook-Pro".
    static var localHostName: String? {
        SCDynamicStoreCopyLocalHostName(nil) as String?
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }
}
