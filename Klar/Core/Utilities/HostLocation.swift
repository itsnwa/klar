import Foundation

/// Where a web address's host is, going by its name alone (nothing is
/// resolved): this Mac, a private network (a home or office network, or a
/// VPN's), or the internet. An HTTP page on this Mac or a private network
/// isn't marked Not secure, as browsers don't flag them, and previews are only
/// fetched from the internet (`ExplorePreviews.isPublicWebAddress`).
nonisolated enum HostLocation: Equatable, Sendable {
    /// `localhost`, `*.localhost`, a loopback address (and 0.0.0.0 or ::,
    /// which reach this Mac too)
    case thisMac
    /// A private, link-local or shared address (100.64.0.0/10, which mesh VPNs
    /// use too), or a name the internet doesn't have: a single label (`router`,
    /// a VPN's name for a machine), `home.arpa`, or one under a top-level
    /// domain that isn't public (`.local`, `.internal`, `.lan`, `.corp`)
    case privateNetwork
    case internet

    /// Nil for an empty host. Brackets around an IPv6 address, its zone and a
    /// trailing dot are fine.
    init?(host: String) {
        var host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host.contains(":"), let zone = host.firstIndex(of: "%") {
            host = String(host[..<zone])
        }
        guard !host.isEmpty else { return nil }

        if host == "localhost" || host.hasSuffix(".localhost") {
            self = .thisMac
        } else if let location = Self.location(ofIPAddress: host) {
            self = location
        } else if let topLevelDomain = host.split(separator: ".").last, host.contains("."),
                  host != "home.arpa", !host.hasSuffix(".home.arpa"),
                  Self.isPublicTopLevelDomain(String(topLevelDomain)) {
            self = .internet
        } else {
            self = .privateNetwork
        }
    }

    /// Nil for an address without a host.
    init?(url: URL) {
        guard let host = url.host else { return nil }
        self.init(host: host)
    }

    /// This Mac or a private network.
    var isLocal: Bool {
        self != .internet
    }

    // MARK: - Addresses

    private static func location(ofIPAddress host: String) -> HostLocation? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return location(ofIPv4: UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        guard host.contains(":"), inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }

        if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] <= 1 {
            return .thisMac // ::1, ::
        }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            // ::ffff:a.b.c.d, an IPv4 address
            return location(ofIPv4: bytes[12...15].reduce(0) { $0 << 8 | UInt32($1) })
        }
        if bytes[0] & 0xfe == 0xfc || bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 {
            return .privateNetwork // fc00::/7 unique local, fe80::/10 link-local
        }
        return .internet
    }

    private static func location(ofIPv4 address: UInt32) -> HostLocation {
        switch (address >> 24, address >> 16 & 0xff) {
        case (0, _), (127, _):
            return .thisMac
        case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127):
            return .privateNetwork
        default:
            return .internet
        }
    }

    // MARK: - Names

    /// Whether a top-level domain is on the public suffix list: `com`, `uk`,
    /// `dev`, not `local`, `internal`, `lan` or `corp`. From CFNetwork's list
    /// (its private `_CFHostIsDomainTopLevel`, which loads it once, ~10 ms);
    /// without it, every one but those set aside for private use.
    private static func isPublicTopLevelDomain(_ label: String) -> Bool {
        if let isDomainTopLevel {
            return isDomainTopLevel(label as CFString).boolValue
        }
        return !privateUseTopLevelDomains.contains(label)
    }

    private typealias IsDomainTopLevel = @convention(c) (CFString) -> DarwinBoolean

    private static let isDomainTopLevel: IsDomainTopLevel? = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY)
        .flatMap { dlsym($0, "_CFHostIsDomainTopLevel") }
        .map { unsafeBitCast($0, to: IsDomainTopLevel.self) }

    private static let privateUseTopLevelDomains: Set<String> = [
        "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private"
    ]
}
