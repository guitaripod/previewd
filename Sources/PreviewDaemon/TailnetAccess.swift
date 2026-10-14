import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

/// The request context every route runs in. It carries the peer's socket address, which is what a
/// tailnet identity is looked up by, and, once the access middleware has ruled, how the request was
/// let in, so a route can tell the client what admitted it.
public struct PreviewRequestContext: RequestContext, RemoteAddressRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let remoteAddress: SocketAddress?
    public var access: AccessGrant?

    public init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }
}

/// How a request got past the door. A client shows this on its server screen so a machine that
/// wanted no password can say why rather than looking unprotected.
public enum AccessGrant: Encodable, Sendable, Equatable {
    case password
    case tailnet(TailnetPeer)
    case open

    private enum Keys: String, CodingKey { case mode, login, node, os }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .password:
            try container.encode("password", forKey: .mode)
        case .open:
            try container.encode("open", forKey: .mode)
        case .tailnet(let peer):
            try container.encode("tailnet", forKey: .mode)
            try container.encodeIfPresent(peer.login, forKey: .login)
            try container.encodeIfPresent(peer.node, forKey: .node)
            try container.encodeIfPresent(peer.os, forKey: .os)
        }
    }

    /// The word `/status` reports as `access`.
    public var mode: String {
        switch self {
        case .password: return "password"
        case .tailnet: return "tailnet"
        case .open: return "open"
        }
    }

    /// The tailnet login that was admitted, for `/status`'s `accessLogin`.
    public var login: String? {
        guard case .tailnet(let peer) = self else { return nil }
        return peer.login
    }
}

/// What tailscaled says about the machine on the other end of a socket: which tailnet user it
/// belongs to (or which tags, for a node that belongs to nobody), what it is called, what it runs.
public struct TailnetPeer: Sendable, Equatable {
    public var login: String?
    public var tags: [String]
    public var node: String?
    public var os: String?

    /// Decodes `tailscale whois --json`. A peer tailscaled does not know is not an error but an
    /// answer, "not on this tailnet", so the initializer fails rather than throwing.
    public init?(whoisJSON data: Data) {
        guard let raw = try? JSONDecoder().decode(Whois.self, from: data) else { return nil }
        login = raw.UserProfile?.LoginName
        tags = raw.Node?.Tags ?? []
        let name = raw.Node?.ComputedName ?? raw.Node?.Name
        node = name.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        os = raw.Node?.Hostinfo?.OS
    }

    public init(login: String?, tags: [String] = [], node: String? = nil, os: String? = nil) {
        self.login = login
        self.tags = tags
        self.node = node
        self.os = os
    }

    private struct Whois: Decodable {
        struct Profile: Decodable { let LoginName: String? }
        struct Hostinfo: Decodable { let OS: String? }
        struct Node: Decodable {
            let Name: String?
            let ComputedName: String?
            let Tags: [String]?
            let Hostinfo: Hostinfo?
        }
        let Node: Node?
        let UserProfile: Profile?
    }
}

/// Who on the tailnet may use this daemon without a password. Read from `PREVIEWD_TAILNET_AUTH`:
/// unset means the machine's own user, since the person who signed this node in is the person the
/// daemon runs as; `off` disables it; anything else is a list of login names and `tag:` names.
public enum TailnetPolicy: Sendable, Equatable {
    case off
    case sameUser
    case allow(Set<String>)

    public static func parse(_ raw: String?) -> TailnetPolicy {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch value {
        case "", "1", "on", "true", "same-user", "self":
            return .sameUser
        case "0", "off", "false", "none":
            return .off
        default:
            let names = value.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
            return names.isEmpty ? .sameUser : .allow(Set(names))
        }
    }

    /// The rule applied to one peer. A node that carries tags belongs to no user, so it is admitted
    /// only by naming its tag; a tailnet with a single user is the same-user case exactly.
    public func admits(_ peer: TailnetPeer, selfLogin: String?) -> Bool {
        switch self {
        case .off:
            return false
        case .sameUser:
            guard let selfLogin, let login = peer.login, peer.tags.isEmpty else { return false }
            return login.lowercased() == selfLogin.lowercased()
        case .allow(let names):
            if let login = peer.login, names.contains(login.lowercased()) { return true }
            return peer.tags.contains { names.contains($0.lowercased()) }
        }
    }
}

/// Whether an address is this machine talking to itself. Both the bind address and the peer's
/// address are asked, because a daemon that listens on loopback needs no door and one that listens
/// anywhere else must have one.
public enum LoopbackAddress {
    public static func matches(_ raw: String) -> Bool {
        var value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        if value == "localhost" || value == "::1" { return true }
        if value.hasPrefix("::ffff:") { value = String(value.dropFirst(7)) }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let first = UInt8(parts[0]), first == 127 else { return false }
        return parts.dropFirst().allSatisfy { UInt8($0) != nil }
    }
}

/// Decides before anything is bound whether the daemon may listen where it was asked to. A daemon
/// that streams a Mac's screen and builds code on request must never be reachable from a network
/// with nothing in front of it.
public enum ListenSafety {
    public enum Verdict: Sendable, Equatable {
        case ok
        case refused(String)
    }

    public static func check(host: String, password: String?, policy: TailnetPolicy, cliFound: Bool) -> Verdict {
        if LoopbackAddress.matches(host) { return .ok }
        if let password, !password.isEmpty { return .ok }
        if policy != .off, cliFound { return .ok }
        if policy == .off {
            return .refused(
                "previewd will not listen on \(host) with no password and tailnet access switched off, so set a password with --password or PREVIEWD_PASSWORD, or unset PREVIEWD_TAILNET_AUTH to let your own tailnet in."
            )
        }
        return .refused(
            "previewd will not listen on \(host) with no password and no Tailscale on this Mac, so set a password with --password or PREVIEWD_PASSWORD, or install Tailscale and sign in."
        )
    }
}

/// Asks tailscaled who is on the other end of a connection. Tailscale already authenticated that
/// node with a key and an account; a password on top of it asks the same person to prove the same
/// thing twice. The lookup goes through the `tailscale` CLI because the local API's socket lives in
/// a different place on every platform and the CLI knows all of them.
public actor TailnetGate {
    private let policy: TailnetPolicy
    private let cli: String?
    private var selfLogin: (value: String?, at: Date)?
    private var cache: [String: (peer: TailnetPeer?, at: Date)] = [:]
    private var logged: Set<String> = []

    static let hitTTL: TimeInterval = 60
    static let missTTL: TimeInterval = 5
    static let selfTTL: TimeInterval = 600

    public init(policy: TailnetPolicy, cli: String?) {
        self.policy = policy
        self.cli = cli
    }

    /// The CLI to ask, wherever this platform keeps it. Nil means tailscale is not on this machine,
    /// in which case there is no tailnet to trust and the gate stays shut.
    public static func locateCLI(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        var candidates = [
            "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/usr/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ]
        let directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        candidates += directories.map { ($0 as NSString).appendingPathComponent("tailscale") }
        return candidates.first(where: isExecutable)
    }

    /// The machine's own tailnet IPv4 address, for `--listen tailnet`.
    public static func tailnetAddress(cli: String) async -> String? {
        guard let output = try? await ProcessRunner.run(cli, ["ip", "-4"], timeout: 4), output.succeeded else {
            return nil
        }
        return firstIPv4(in: output.text)
    }

    /// The first line of `tailscale ip -4` that is an IPv4 address, and nothing else that happens
    /// to be printed.
    static func firstIPv4(in text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { line in
            let parts = line.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
        }
    }

    public var isActive: Bool { policy != .off && cli != nil }

    func grant(for address: SocketAddress?, logger: Logger) async -> AccessGrant? {
        guard isActive, let cli, let ip = address?.ipAddress else { return nil }
        guard let peer = await lookup(ip, cli: cli) else { return nil }
        let own = await currentSelfLogin(cli: cli)
        guard policy.admits(peer, selfLogin: own) else {
            if logged.insert("deny:\(ip)").inserted {
                logger.info(
                    "tailnet peer refused",
                    metadata: [
                        "ip": "\(ip)", "login": "\(peer.login ?? "-")",
                        "tags": "\(peer.tags.joined(separator: ","))",
                    ])
            }
            return nil
        }
        if logged.insert("allow:\(ip)").inserted {
            logger.info(
                "tailnet peer admitted",
                metadata: [
                    "ip": "\(ip)", "login": "\(peer.login ?? "-")", "node": "\(peer.node ?? "-")",
                ])
        }
        return .tailnet(peer)
    }

    private func lookup(_ ip: String, cli: String) async -> TailnetPeer? {
        if let hit = cache[ip] {
            let ttl = hit.peer == nil ? Self.missTTL : Self.hitTTL
            if Date().timeIntervalSince(hit.at) < ttl { return hit.peer }
        }
        let output = try? await ProcessRunner.run(cli, ["whois", "--json", ip], timeout: 4)
        let peer = output.flatMap { TailnetPeer(whoisJSON: $0.stdout) }
        cache[ip] = (peer, Date())
        if cache.count > 256 { cache = cache.filter { Date().timeIntervalSince($0.value.at) < Self.hitTTL } }
        return peer
    }

    private func currentSelfLogin(cli: String) async -> String? {
        if let selfLogin, Date().timeIntervalSince(selfLogin.at) < Self.selfTTL {
            return selfLogin.value
        }
        let output = try? await ProcessRunner.run(cli, ["status", "--json"], timeout: 4)
        let value = output.flatMap { Self.selfLogin(statusJSON: $0.stdout) }
        selfLogin = (value, Date())
        return value
    }

    /// The login this node was signed in with, from `tailscale status --json`.
    static func selfLogin(statusJSON data: Data) -> String? {
        guard let status = try? JSONDecoder().decode(Status.self, from: data),
            let id = status.me?.UserID
        else { return nil }
        return status.User?["\(id)"]?.LoginName
    }

    private struct Status: Decodable {
        struct Node: Decodable { let UserID: Int64? }
        struct User: Decodable { let LoginName: String? }
        let me: Node?
        let User: [String: User]?

        private enum CodingKeys: String, CodingKey {
            case me = "Self"
            case User
        }
    }
}

/// The door. A request is admitted by the password when it carries the right one, by being this
/// machine talking to itself, and by the tailnet when its peer is someone the policy names;
/// otherwise it is refused with the same challenge as ever, plus a header and a body saying when the
/// refusal was the tailnet's, so a client does not ask for a password that does not exist.
struct AccessMiddleware: RouterMiddleware {
    typealias Context = PreviewRequestContext

    private let expected: [UInt8]?
    private let gate: TailnetGate?

    init(password: String?, gate: TailnetGate?) {
        expected = password.flatMap { $0.isEmpty ? nil : Array($0.utf8) }
        self.gate = gate
    }

    func handle(
        _ request: Request, context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var context = context
        if let expected, Self.password(in: request.headers[.authorization]).map({ Self.same($0, expected) }) == true {
            context.access = .password
            return try await next(request, context)
        }
        if let ip = context.remoteAddress?.ipAddress, LoopbackAddress.matches(ip) {
            context.access = .open
            return try await next(request, context)
        }
        if let gate, let grant = await gate.grant(for: context.remoteAddress, logger: context.logger) {
            context.access = grant
            return try await next(request, context)
        }
        return try Self.refusal(passwordSet: expected != nil, gateActive: await gate?.isActive ?? false)
    }

    /// The secret after the first colon of a Basic header. The user name is free-form: what a client
    /// calls itself is not a credential.
    static func password(in header: String?) -> [UInt8]? {
        guard let header, header.hasPrefix("Basic "),
            let decoded = Data(base64Encoded: String(header.dropFirst(6))),
            let colon = decoded.firstIndex(of: UInt8(ascii: ":"))
        else { return nil }
        return Array(decoded[decoded.index(after: colon)...])
    }

    /// Compares without stopping at the first difference, so the time taken says nothing about how
    /// much of a guess was right.
    static func same(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        var difference = left.count ^ right.count
        for index in 0..<min(left.count, right.count) { difference |= Int(left[index] ^ right[index]) }
        return difference == 0
    }

    private static func refusal(passwordSet: Bool, gateActive: Bool) throws -> Response {
        var headers = HTTPFields()
        headers[.wwwAuthenticate] = "Basic realm=\"previewd\""
        guard gateActive else { return Response(status: .unauthorized, headers: headers) }
        headers[.contentType] = "application/json"
        let accessName = HTTPField.Name("X-Previewd-Access")
        let refusal: [String: String]
        if passwordSet {
            if let accessName { headers[accessName] = "tailnet,password" }
            refusal = [
                "error": "unauthorized",
                "detail": "sign this device into the daemon's tailnet account, or send its password",
            ]
        } else {
            if let accessName { headers[accessName] = "tailnet-only" }
            refusal = [
                "error": "tailnet-only",
                "detail": "this daemon admits only devices signed into its own tailnet account and has no password",
            ]
        }
        let body = try JSONEncoder().encode(refusal)
        return Response(status: .unauthorized, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: body)))
    }
}
