import Foundation
import Network

/// Who is on the other end of a connection, as far as the Mac can tell.
///
/// The companion link is plain HTTP, so anything that changes the Mac or hands
/// out a credential is accepted only from the local network or Tailscale.  A
/// phone reaching the Mac through a forwarded port arrives from a public
/// address and may read the snapshot with a valid token, nothing more.
///
/// This judges the address the connection arrived from.  A router that rewrites
/// forwarded traffic to its own LAN address (SNAT, hairpin NAT) makes that
/// traffic look local, so port forwarding is still not safe.  Encrypting the
/// link is the real fix and is tracked as a follow-up.  A Cloudflare Tunnel
/// daemon on this Mac arrives over loopback; `resolvingForwardedClient(in:)`
/// judges those requests by the client the tunnel names, so a phone on a
/// tunnel reads the snapshot like any outside client and controls nothing.
struct CompanionPeer: Equatable, Sendable {
    /// The client's address with zone ids and IPv4-in-IPv6 wrapping removed,
    /// so one client is one key.  The auth throttle counts by this.
    var key: String
    /// Loopback, link-local, private (RFC 1918 and unique-local) or Tailscale.
    var isTrusted: Bool
    /// Whether this connection is proven to have arrived over Tailscale.  Only
    /// `provingTailscaleArrival` sets it, from the kernel's view of the socket.
    /// A client address alone never does, and neither does a forwarded header,
    /// which a client could write.
    var arrivedOverTailscale = false

    /// Used when the address cannot be read.  Never trusted.
    static let unknown = CompanionPeer(key: "unknown", isTrusted: false)

    static func from(_ endpoint: NWEndpoint?) -> CompanionPeer {
        guard case let .hostPort(host, _)? = endpoint else { return .unknown }
        switch host {
        case .ipv4(let address):
            return make(ipv4: [UInt8](address.rawValue))
        case .ipv6(let address):
            return make(ipv6: [UInt8](address.rawValue))
        case .name(let name, _):
            // An accepted connection always has a numeric peer; a name means
            // something unexpected, so it is not trusted.
            return CompanionPeer(key: name, isTrusted: false)
        @unknown default:
            return .unknown
        }
    }

    /// This peer, marked as having arrived over Tailscale if the socket proves it.
    ///
    /// Both ends have to agree.  The client's address must be in Tailscale's
    /// range, and the address it connected to must be one this Mac holds on a
    /// `utun` interface.  The second half is what tells Tailscale from a carrier
    /// that hands out the same 100.64.0.0/10 range to a home router: there the
    /// Mac's own address sits on a Wi-Fi or Ethernet interface.  A host on the
    /// local network that forges a Tailscale source address never completes the
    /// handshake, because the Mac's reply is routed into the tunnel.
    func provingTailscaleArrival(
        remote: NWEndpoint?,
        local: NWEndpoint?,
        tunnelAddresses: () -> Set<String> = CompanionPeer.localTunnelAddresses
    ) -> CompanionPeer {
        var copy = self
        copy.arrivedOverTailscale = false
        guard let remote, let local,
              Self.isTailscaleAddress(remote), Self.isTailscaleAddress(local),
              let localKey = Self.addressKey(local), tunnelAddresses().contains(localKey) else {
            return copy
        }
        copy.arrivedOverTailscale = true
        return copy
    }

    /// Tailscale's two ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
    static func isTailscaleIPv4(_ b: [UInt8]) -> Bool {
        b.count == 4 && b[0] == 100 && (64...127).contains(b[1])
    }

    static func isTailscaleIPv6(_ b: [UInt8]) -> Bool {
        if b.count == 16, let embedded = mappedIPv4(b) { return isTailscaleIPv4(embedded) }
        return b.count == 16 && Array(b.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
    }

    /// Whether a numeric endpoint is in Tailscale's ranges.  A name is not.
    static func isTailscaleAddress(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return isTailscaleIPv4([UInt8](address.rawValue))
        case .ipv6(let address): return isTailscaleIPv6([UInt8](address.rawValue))
        default: return false
        }
    }

    /// Whether the phone is about to reach the Mac over Tailscale, so it can
    /// offer the server controls.  Only a hint for the buttons: the Mac decides
    /// from the socket.  A Bonjour service is on the local link, never Tailscale.
    /// Port 443 and a TLS link are Tailscale Serve's shape, which reaches the Mac
    /// over loopback and is always refused, so they are not offered either.
    static func isTailscaleEndpoint(_ endpoint: NWEndpoint, usesTLS: Bool = false) -> Bool {
        guard !usesTLS, case let .hostPort(host, port) = endpoint, port.rawValue != 443 else { return false }
        if case .name(let name, _) = host {
            var lowered = name.lowercased()
            if lowered.hasSuffix(".") { lowered.removeLast() }
            return lowered.hasSuffix(".ts.net")
        }
        return isTailscaleAddress(endpoint)
    }

    /// One form for an address, whichever way it was spelled.
    static func addressKey(_ endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return make(ipv4: [UInt8](address.rawValue)).key
        case .ipv6(let address): return make(ipv6: [UInt8](address.rawValue)).key
        default: return nil
        }
    }

    /// The Tailscale-range addresses this Mac holds on `utun` interfaces.
    static func localTunnelAddresses() -> Set<String> {
        var result = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard String(cString: pointer.pointee.ifa_name).hasPrefix("utun"), let address = pointer.pointee.ifa_addr else { continue }
            if address.pointee.sa_family == sa_family_t(AF_INET) {
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin_addr) { [UInt8]($0) }
                }
                if isTailscaleIPv4(bytes) { result.insert(make(ipv4: bytes).key) }
            } else if address.pointee.sa_family == sa_family_t(AF_INET6) {
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin6_addr) { [UInt8]($0) }
                }
                if isTailscaleIPv6(bytes) { result.insert(make(ipv6: bytes).key) }
            }
        }
        return result
    }

    /// Key for a forwarded request whose client address cannot be read.
    static let unreadableForwardedKey = "forwarded"

    /// The IPv6 loopback address (`::1`) as `make(ipv6:)` keys it.
    private static let ipv6LoopbackKey = String(repeating: "0", count: 31) + "1"

    /// Whether the connection came from this Mac itself, which is where a
    /// tunnel daemon such as `cloudflared` connects from.
    var isLoopback: Bool {
        key.hasPrefix("127.") || key == Self.ipv6LoopbackKey
    }

    /// The peer a request should be judged as.  A Cloudflare Tunnel daemon on
    /// this Mac connects over loopback, which would make every tunnel request
    /// look local, so a loopback request that names its client in a forwarded
    /// header is judged by that client instead: a public address is not
    /// trusted and is throttled under its own key.  A loopback request with
    /// tunnel marks but no client address it can read is not trusted either.
    ///
    /// Forwarded headers from any other peer are ignored.  A LAN or Tailscale
    /// phone talks to the Mac directly, and honouring its headers would let it
    /// borrow another address's throttle key (locking that client out) or
    /// rotate keys to dodge the per-address limit on wrong codes.
    func resolvingForwardedClient(in request: Data) -> CompanionPeer {
        guard isLoopback else { return self }
        if let clientIP = CompanionHTTP.forwardedClientIP(in: request) {
            return Self.forwarded(clientIP)
        }
        if CompanionHTTP.isForwardedTunnel(in: request) {
            return CompanionPeer(key: Self.unreadableForwardedKey, isTrusted: false)
        }
        return self
    }

    /// A forwarded client address judged like a direct peer's.  Anything that
    /// is not a bare IPv4 or IPv6 address is not trusted.
    static func forwarded(_ clientIP: String) -> CompanionPeer {
        if let v4 = IPv4Address(clientIP) {
            return make(ipv4: [UInt8](v4.rawValue))
        }
        if let v6 = IPv6Address(clientIP) {
            return make(ipv6: [UInt8](v6.rawValue))
        }
        return CompanionPeer(key: unreadableForwardedKey, isTrusted: false)
    }

    struct ManualAddress {
        var host: String
        var port: NWEndpoint.Port
        var useTLS: Bool?
    }

    enum ManualAddressError: Error {
        case invalidHost
        case invalidPort
    }

    static func parseManualAddress(
        _ address: String,
        port: String,
        useTLS: Bool,
        defaultPort: Int
    ) throws(ManualAddressError) -> ManualAddress {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var explicitTLS: Bool? = useTLS ? true : nil
        if host.lowercased().hasPrefix("https://") {
            explicitTLS = true
            host = String(host.dropFirst("https://".count))
        } else if host.lowercased().hasPrefix("http://") {
            explicitTLS = false
            host = String(host.dropFirst("http://".count))
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        guard let split = splitHostAndPort(host), !split.host.isEmpty else { throw .invalidHost }

        let portField = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let fieldPort = portField.isEmpty ? nil : parsePort(portField)
        guard portField.isEmpty || fieldPort != nil else { throw .invalidPort }
        let resolvedPort: UInt16?
        if let inlinePort = split.port {
            resolvedPort = parsePort(inlinePort)
        } else {
            resolvedPort = fieldPort ?? (explicitTLS == true ? 443 : UInt16(exactly: defaultPort))
        }
        guard let resolvedPort, resolvedPort > 0, let endpointPort = NWEndpoint.Port(rawValue: resolvedPort) else {
            throw .invalidPort
        }
        if resolvedPort == 443 { explicitTLS = true }
        return ManualAddress(host: split.host, port: endpointPort, useTLS: explicitTLS)
    }

    private static func parsePort(_ port: some StringProtocol) -> UInt16? {
        guard port.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt16(port), value > 0 else { return nil }
        return value
    }

    /// Keep bare IPv6 literals whole. Only brackets disambiguate an IPv6
    /// port from an all-digit final address group.
    private static func splitHostAndPort(_ raw: String) -> (host: String, port: Substring?)? {
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return nil }
            let host = String(raw[raw.index(after: raw.startIndex)..<close])
            let rest = raw[raw.index(after: close)...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return nil }
            return (host, rest.isEmpty ? nil : rest.dropFirst())
        }
        if let colon = raw.firstIndex(of: ":"), colon == raw.lastIndex(of: ":") {
            return (String(raw[..<colon]), raw[raw.index(after: colon)...])
        }
        return (raw, nil)
    }

    /// Whether the phone should treat the Mac it is about to send a secret to
    /// as being on the local network or Tailscale.  A Bonjour service was found
    /// on the local link; an address is judged like a peer's; a name is trusted
    /// only if it is a MagicDNS, `.local` or `localhost` name, because any other
    /// name can point anywhere.  The port says nothing: 443 proves neither that
    /// the link is encrypted nor who answers, and a tunnel's edge reads what it
    /// carries.  The Mac refuses controls from outside regardless, but it reads
    /// a request before it can refuse it, so a secret must not be sent to a Mac
    /// that is only reachable over the public internet or a tunnel.
    static func isTrustedEndpoint(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .service:
            return true
        case .hostPort(let host, _):
            if case .name(let name, _) = host {
                // A fully qualified name may end in a dot ("studio.local.").  Only
                // that dot is dropped: a leading one is not part of a real name.
                var lowered = name.lowercased()
                if lowered.hasSuffix(".") { lowered.removeLast() }
                return lowered.hasSuffix(".ts.net") || lowered.hasSuffix(".local") || lowered == "localhost"
            }
            return from(endpoint).isTrusted
        default:
            return false
        }
    }

    static func make(ipv4 bytes: [UInt8]) -> CompanionPeer {
        guard bytes.count == 4 else { return .unknown }
        return CompanionPeer(key: bytes.map(String.init).joined(separator: "."), isTrusted: isTrustedIPv4(bytes))
    }

    static func make(ipv6 bytes: [UInt8]) -> CompanionPeer {
        guard bytes.count == 16 else { return .unknown }
        if let embedded = mappedIPv4(bytes) {
            return make(ipv4: embedded)
        }
        return CompanionPeer(key: bytes.map { String(format: "%02x", $0) }.joined(), isTrusted: isTrustedIPv6(bytes))
    }

    /// `::ffff:a.b.c.d`, how a dual-stack socket shows an IPv4 client.
    private static func mappedIPv4(_ b: [UInt8]) -> [UInt8]? {
        guard b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff else { return nil }
        return Array(b[12..<16])
    }

    static func isTrustedIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        switch (b[0], b[1]) {
        case (127, _): return true                         // loopback
        case (10, _): return true                          // RFC 1918
        case (172, 16...31): return true                   // RFC 1918
        case (192, 168): return true                       // RFC 1918
        case (169, 254): return true                       // link-local
        case (100, 64...127): return true                  // carrier-grade NAT range, which Tailscale uses
        default: return false
        }
    }

    static func isTrustedIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if let embedded = mappedIPv4(b) { return isTrustedIPv4(embedded) }
        if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return true }   // ::1
        if b[0] == 0xfe, (b[1] & 0xc0) == 0x80 { return true }              // fe80::/10 link-local
        if (b[0] & 0xfe) == 0xfc { return true }                            // fc00::/7 unique-local, includes Tailscale's fd7a:115c:a1e0::/48
        // Home Wi-Fi with global unicast IPv6 (2000::/3): check if client shares a /64 prefix with any local interface
        if (b[0] & 0xe0) == 0x20 {
            let prefixes = localIPv6Prefixes()
            if prefixes.contains(where: { b.starts(with: $0) }) { return true }
        }
        return false
    }

    private static func localIPv6Prefixes() -> [[UInt8]] {
        var prefixes: [[UInt8]] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0,
               let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) {
                sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var bytes = [UInt8](repeating: 0, count: 16)
                    withUnsafeBytes(of: sin6.pointee.sin6_addr) { raw in
                        for i in 0..<min(16, raw.count) { bytes[i] = raw[i] }
                    }
                    if (bytes[0] & 0xe0) == 0x20 {
                        prefixes.append(Array(bytes.prefix(8)))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return prefixes
    }
}
