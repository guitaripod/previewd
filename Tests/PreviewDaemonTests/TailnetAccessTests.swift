import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

@Suite("Tailnet access")
struct TailnetAccessTests {
    private let whois = Data(
        """
        {"Node":{"Name":"macbook.taila1a09.ts.net.","ComputedName":"macbook","Tags":null,
        "Hostinfo":{"OS":"macOS"}},"UserProfile":{"LoginName":"me@example.com","DisplayName":"me"}}
        """.utf8)

    @Test("whois is read down to login, node and OS")
    func readsWhois() {
        let peer = TailnetPeer(whoisJSON: whois)
        #expect(peer?.login == "me@example.com")
        #expect(peer?.node == "macbook")
        #expect(peer?.os == "macOS")
        #expect(peer?.tags.isEmpty == true)
    }

    @Test("a tagged node is read by its tags and its trailing dot is dropped")
    func readsTaggedNode() {
        let json = Data(
            """
            {"Node":{"Name":"ci.taila1a09.ts.net.","Tags":["tag:ci"]},"UserProfile":{"LoginName":"tagged-devices"}}
            """.utf8)
        let peer = TailnetPeer(whoisJSON: json)
        #expect(peer?.tags == ["tag:ci"])
        #expect(peer?.node == "ci.taila1a09.ts.net")
    }

    @Test("a peer tailscaled does not know is no peer")
    func unknownPeer() {
        #expect(TailnetPeer(whoisJSON: Data("peer not found\n".utf8)) == nil)
        #expect(TailnetPeer(whoisJSON: Data()) == nil)
    }

    @Test("the policy is spelled the way an env var is", arguments: [
        (nil, TailnetPolicy.sameUser), ("", .sameUser), ("  ", .sameUser), ("on", .sameUser), ("1", .sameUser),
        ("true", .sameUser), ("same-user", .sameUser), ("SELF", .sameUser),
        ("off", .off), ("0", .off), ("False", .off), ("none", .off),
        ("Me@Example.com, tag:agents", .allow(["me@example.com", "tag:agents"])),
        ("a@b.c", .allow(["a@b.c"])),
        (",", .sameUser),
    ] as [(String?, TailnetPolicy)])
    func parsesPolicy(raw: String?, expected: TailnetPolicy) {
        #expect(TailnetPolicy.parse(raw) == expected)
    }

    @Test("same-user admits the node's own account and nobody else")
    func sameUser() {
        let mine = TailnetPeer(login: "Me@Example.com")
        let theirs = TailnetPeer(login: "guest@example.com")
        let tagged = TailnetPeer(login: nil, tags: ["tag:server"])
        let taggedWithLogin = TailnetPeer(login: "me@example.com", tags: ["tag:server"])
        #expect(TailnetPolicy.sameUser.admits(mine, selfLogin: "me@example.com"))
        #expect(!TailnetPolicy.sameUser.admits(theirs, selfLogin: "me@example.com"))
        #expect(!TailnetPolicy.sameUser.admits(tagged, selfLogin: "me@example.com"))
        #expect(!TailnetPolicy.sameUser.admits(taggedWithLogin, selfLogin: "me@example.com"))
        #expect(!TailnetPolicy.sameUser.admits(mine, selfLogin: nil))
    }

    @Test("an allow list names logins and tags")
    func allowList() {
        let policy = TailnetPolicy.allow(["guest@example.com", "tag:agents"])
        #expect(policy.admits(TailnetPeer(login: "Guest@Example.com"), selfLogin: "me@example.com"))
        #expect(policy.admits(TailnetPeer(login: nil, tags: ["tag:agents"]), selfLogin: nil))
        #expect(policy.admits(TailnetPeer(login: nil, tags: ["TAG:Agents"]), selfLogin: nil))
        #expect(!policy.admits(TailnetPeer(login: "me@example.com"), selfLogin: "me@example.com"))
        #expect(!policy.admits(TailnetPeer(login: nil, tags: ["tag:other"]), selfLogin: nil))
    }

    @Test("off admits nobody, whoever they are")
    func off() {
        #expect(!TailnetPolicy.off.admits(TailnetPeer(login: "me@example.com"), selfLogin: "me@example.com"))
        #expect(!TailnetPolicy.off.admits(TailnetPeer(login: nil, tags: ["tag:a"]), selfLogin: nil))
    }

    @Test("the grant tells a client what let it in")
    func encodesGrant() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let tailnet = try String(
            decoding: encoder.encode(AccessGrant.tailnet(TailnetPeer(login: "me@example.com", node: "iphone", os: "iOS"))),
            as: UTF8.self)
        #expect(tailnet == #"{"login":"me@example.com","mode":"tailnet","node":"iphone","os":"iOS"}"#)
        #expect(try String(decoding: encoder.encode(AccessGrant.password), as: UTF8.self) == #"{"mode":"password"}"#)
        #expect(try String(decoding: encoder.encode(AccessGrant.open), as: UTF8.self) == #"{"mode":"open"}"#)
    }

    @Test("status words come from the grant")
    func statusWords() {
        #expect(AccessGrant.open.mode == "open")
        #expect(AccessGrant.password.mode == "password")
        #expect(AccessGrant.tailnet(TailnetPeer(login: "me@example.com")).mode == "tailnet")
        #expect(AccessGrant.tailnet(TailnetPeer(login: "me@example.com")).login == "me@example.com")
        #expect(AccessGrant.password.login == nil)
    }

    @Test("this machine's own status is read down to the login of its node")
    func readsSelfLogin() {
        let json = Data(
            """
            {"Self":{"UserID":42},"User":{"42":{"LoginName":"me@example.com"},"7":{"LoginName":"other@example.com"}}}
            """.utf8)
        #expect(TailnetGate.selfLogin(statusJSON: json) == "me@example.com")
        #expect(TailnetGate.selfLogin(statusJSON: Data("{}".utf8)) == nil)
        #expect(TailnetGate.selfLogin(statusJSON: Data()) == nil)
    }

    @Test("the tailnet address is the first IPv4 line and nothing else")
    func readsTailnetAddress() {
        #expect(TailnetGate.firstIPv4(in: "100.101.102.103\n") == "100.101.102.103")
        #expect(TailnetGate.firstIPv4(in: "warning: something\n100.64.0.9\n") == "100.64.0.9")
        #expect(TailnetGate.firstIPv4(in: "fd7a:115c:a1e0::1\n") == nil)
        #expect(TailnetGate.firstIPv4(in: "") == nil)
    }

    @Test("the CLI is found in the first place that holds one, then on the PATH")
    func locatesCLI() {
        let onPath = TailnetGate.locateCLI(
            environment: ["PATH": "/nowhere:/custom/bin"], isExecutable: { $0 == "/custom/bin/tailscale" })
        #expect(onPath == "/custom/bin/tailscale")
        let brew = TailnetGate.locateCLI(
            environment: ["PATH": "/custom/bin"],
            isExecutable: { $0 == "/opt/homebrew/bin/tailscale" || $0 == "/custom/bin/tailscale" })
        #expect(brew == "/opt/homebrew/bin/tailscale")
        #expect(TailnetGate.locateCLI(environment: [:], isExecutable: { _ in false }) == nil)
    }

    @Test("a Basic header yields the secret after the first colon, whatever the user name")
    func readsPassword() {
        func header(_ raw: String) -> String { "Basic " + Data(raw.utf8).base64EncodedString() }
        #expect(AccessMiddleware.password(in: header("anyone:s3cret")) == Array("s3cret".utf8))
        #expect(AccessMiddleware.password(in: header(":s3cret")) == Array("s3cret".utf8))
        #expect(AccessMiddleware.password(in: header("u:a:b")) == Array("a:b".utf8))
        #expect(AccessMiddleware.password(in: header("u:")) == [])
        #expect(AccessMiddleware.password(in: header("nocolon")) == nil)
        #expect(AccessMiddleware.password(in: "Bearer abc") == nil)
        #expect(AccessMiddleware.password(in: nil) == nil)
    }

    @Test("passwords are compared whole")
    func comparesWhole() {
        #expect(AccessMiddleware.same(Array("abc".utf8), Array("abc".utf8)))
        #expect(!AccessMiddleware.same(Array("abc".utf8), Array("abd".utf8)))
        #expect(!AccessMiddleware.same(Array("abc".utf8), Array("abcd".utf8)))
        #expect(!AccessMiddleware.same([], Array("a".utf8)))
    }

    @Test("loopback is recognised in every spelling a socket or a flag uses", arguments: [
        ("127.0.0.1", true), ("127.1.2.3", true), ("::1", true), ("[::1]", true), ("localhost", true),
        ("::ffff:127.0.0.1", true), ("0.0.0.0", false), ("100.101.102.103", false), ("192.168.1.5", false),
        ("127.0.0.1.evil.example", false), ("127.0.0", false), ("::", false), ("mac.local", false),
    ] as [(String, Bool)])
    func loopback(address: String, expected: Bool) {
        #expect(LoopbackAddress.matches(address) == expected)
    }

    @Test("the safety rule lets loopback alone, and anything else only behind a door")
    func safetyRule() {
        let sameUser = TailnetPolicy.sameUser
        #expect(ListenSafety.check(host: "127.0.0.1", password: nil, policy: .off, cliFound: false) == .ok)
        #expect(ListenSafety.check(host: "::1", password: nil, policy: sameUser, cliFound: false) == .ok)
        #expect(ListenSafety.check(host: "0.0.0.0", password: "pw", policy: .off, cliFound: false) == .ok)
        #expect(ListenSafety.check(host: "0.0.0.0", password: nil, policy: sameUser, cliFound: true) == .ok)
        #expect(ListenSafety.check(host: "100.64.0.9", password: nil, policy: .allow(["a@b.c"]), cliFound: true) == .ok)
        #expect(ListenSafety.check(host: "0.0.0.0", password: "", policy: sameUser, cliFound: true) == .ok)
    }

    @Test("an unprotected network bind is refused with one sentence saying what to do")
    func safetyRefusals() {
        let noCLI = ListenSafety.check(host: "0.0.0.0", password: nil, policy: .sameUser, cliFound: false)
        let off = ListenSafety.check(host: "0.0.0.0", password: nil, policy: .off, cliFound: true)
        let emptyPassword = ListenSafety.check(host: "192.168.1.5", password: "", policy: .off, cliFound: false)
        for verdict in [noCLI, off, emptyPassword] {
            guard case .refused(let sentence) = verdict else {
                Issue.record("expected a refusal, got \(verdict)")
                continue
            }
            #expect(sentence.contains("--password"))
            #expect(sentence.hasSuffix("."))
            #expect(!sentence.contains("\n"))
        }
        guard case .refused(let noTailscale) = noCLI, case .refused(let switchedOff) = off else { return }
        #expect(noTailscale.contains("install Tailscale"))
        #expect(switchedOff.contains("PREVIEWD_TAILNET_AUTH"))
    }

    @Test("the status carries the login that was admitted, and an absent one decodes as nil")
    func statusLogin() throws {
        let base = PreviewStatus(
            version: "0.2.0", host: HostFacts(name: "m", os: "x", arch: "arm64"), xcode: nil, runtimes: [],
            streaming: StreamingFacts(encodings: ["mjpeg"], maximumFramesPerSecond: 60, touch: false, tool: nil),
            access: "tailnet", accessLogin: "me@example.com")
        let encoded = try String(decoding: PreviewJSON.encoder.encode(base), as: UTF8.self)
        #expect(encoded.hasPrefix(#"{"access":"tailnet","accessLogin":"me@example.com","host":"#))
        #expect(try PreviewJSON.decoder.decode(PreviewStatus.self, from: Data(encoded.utf8)) == base)

        var anonymous = base
        anonymous.accessLogin = nil
        let plain = try String(decoding: PreviewJSON.encoder.encode(anonymous), as: UTF8.self)
        #expect(!plain.contains("accessLogin"))
        #expect(try PreviewJSON.decoder.decode(PreviewStatus.self, from: Data(plain.utf8)).accessLogin == nil)
    }
}
