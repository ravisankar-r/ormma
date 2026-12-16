import Darwin
import Foundation

/// Where a resolved address sits. Only `loopback` and (opt-in) `privateNetwork` may receive passages.
public enum LocalAddressClass: Sendable, Equatable {
    case loopback
    case privateNetwork
    case publicAddress
}

/// Resolves a host name to numeric addresses (IPv4 and IPv6 text). Injectable so tests need no DNS.
public typealias HostResolver = @Sendable (String) -> [String]

/// An endpoint that passed the locality policy, ready to request.
public struct AuthorizedEndpoint: Sendable {
    /// URL to request. For plain-http host names it carries the address that was checked (no second lookup).
    public let url: URL
    /// Original `Host` header value when `url` was rewritten to a numeric address.
    public let hostHeader: String?
}

/// Locality rules for local model servers.
/// Default: loopback only. Opt-in: also private/link-local addresses. Public addresses are always refused,
/// including host names that resolve to a public address (checked once per request, on the resolved address).
public enum LocalEndpointPolicy {
    // MARK: Address classification

    /// Classifies a numeric IPv4/IPv6 literal. Returns nil if `host` is not a numeric address.
    public static func classify(ipLiteral host: String) -> LocalAddressClass? {
        var h = host
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if let zone = h.firstIndex(of: "%") { h = String(h[..<zone]) }   // fe80::1%en0
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 {
            return classifyV4(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, h, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            return classifyV6(b)
        }
        return nil
    }

    private static func classifyV4(_ a: UInt32) -> LocalAddressClass {
        let o1 = a >> 24, o2 = (a >> 16) & 0xff
        if o1 == 127 { return .loopback }
        if o1 == 10 { return .privateNetwork }
        if o1 == 172, (16...31).contains(o2) { return .privateNetwork }
        if o1 == 192, o2 == 168 { return .privateNetwork }
        if o1 == 100, (64...127).contains(o2) { return .privateNetwork }   // 100.64/10
        return .publicAddress
    }

    private static func classifyV6(_ b: [UInt8]) -> LocalAddressClass {
        guard b.count == 16 else { return .publicAddress }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return .loopback }          // ::1
        if b[0] == 0xfe, (b[1] & 0xc0) == 0x80 { return .privateNetwork }              // fe80::/10
        if (b[0] & 0xfe) == 0xfc { return .privateNetwork }                            // fc00::/7
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {           // ::ffff:a.b.c.d
            let a = (UInt32(b[12]) << 24) | (UInt32(b[13]) << 16) | (UInt32(b[14]) << 8) | UInt32(b[15])
            return classifyV4(a)
        }
        return .publicAddress
    }

    public static func isAllowed(_ cls: LocalAddressClass, allowLocalNetwork: Bool) -> Bool {
        switch cls {
        case .loopback: return true
        case .privateNetwork: return allowLocalNetwork
        case .publicAddress: return false
        }
    }

    // MARK: URL handling

    /// Trims, strips a trailing slash and (for OpenAI-compatible servers) a trailing `/v1`.
    public static func normalizedBase(_ raw: String, stripV1: Bool) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if stripV1, s.lowercased().hasSuffix("/v1") { s.removeLast(3) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Syntactic check only (no DNS): is this URL possibly allowed?
    /// Loopback literals and `localhost` always; with `allowLocalNetwork`, private literals, `.local` names and
    /// other host names (which `authorize` then resolves and checks). Public literals never.
    /// `http://127.0.0.1@evil.com` parses with host `evil.com` and is rejected as a user-info URL anyway.
    public static func syntacticallyAllowed(_ endpoint: String, allowLocalNetwork: Bool) -> URL? {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if let cls = classify(ipLiteral: host) {
            return isAllowed(cls, allowLocalNetwork: allowLocalNetwork) ? url : nil
        }
        if host == "localhost" { return url }
        return allowLocalNetwork ? url : nil
    }

    /// Full check for one request: syntax, then resolve the host once and check every resolved address.
    public static func authorize(
        _ url: URL,
        allowLocalNetwork: Bool,
        resolver: HostResolver = LocalEndpointPolicy.systemResolve
    ) throws -> AuthorizedEndpoint {
        guard syntacticallyAllowed(url.absoluteString, allowLocalNetwork: allowLocalNetwork) != nil,
              let host = url.host?.lowercased() else {
            throw OrmmaError.nonLoopbackEndpointRejected(url.absoluteString)
        }
        if classify(ipLiteral: host) != nil {
            return AuthorizedEndpoint(url: url, hostHeader: nil)
        }
        let addresses = resolver(host)
        guard !addresses.isEmpty else {
            throw OrmmaError.localLLMUnavailable("Could not resolve \(host).")
        }
        for a in addresses {
            guard let cls = classify(ipLiteral: a), isAllowed(cls, allowLocalNetwork: allowLocalNetwork) else {
                throw OrmmaError.nonLoopbackEndpointRejected("\(host) resolves to \(a)")
            }
        }
        // Plain http: connect to the address we just checked, so a second lookup cannot change the answer.
        if url.scheme?.lowercased() == "http",
           let v4 = addresses.first(where: { var x = in_addr(); return inet_pton(AF_INET, $0, &x) == 1 }),
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let original = url.port.map { "\(host):\($0)" } ?? host
            comps.host = v4
            if let rewritten = comps.url { return AuthorizedEndpoint(url: rewritten, hostHeader: original) }
        }
        return AuthorizedEndpoint(url: url, hostHeader: nil)
    }

    /// Default resolver: getaddrinfo, numeric results, de-duplicated.
    public static let systemResolve: HostResolver = { host in
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: buf)
                if !out.contains(s) { out.append(s) }
            }
            p = ai.pointee.ai_next
        }
        return out
    }
}
