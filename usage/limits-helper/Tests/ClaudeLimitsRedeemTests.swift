import Foundation
import Testing
@testable import ClaudeLimitsRedeem

struct ClaudeLimitsRedeemTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let session = ClaudeResetSession(cookie: "synthetic-cookie", organization: "synthetic-org")

    @Test(arguments: [
        (ClaudeResetKind.full, ["five_hour", "seven_day"], false),
        (.weekly, ["seven_day"], false),
        (.fable, ["five_hour", "seven_day"], true),
        (.session, ["five_hour"], false),
        (.any, ["five_hour"], false),
    ])
    func `selects earliest matching usable grant and sanitizes response`(
        kind: ClaudeResetKind, clears: [String], fable: Bool) async throws
    {
        let earliest = self.grant("synthetic-first", clears: clears, fable: fable, expiry: 60)
        let later = self.grant("synthetic-later", clears: clears, fable: fable, expiry: 120)
        let paused = self.grant("synthetic-paused", clears: clears, fable: fable, expiry: 1, paused: true)
        let expired = self.grant("synthetic-expired", clears: clears, fable: fable, expiry: 0)
        var future = self.grant("synthetic-future", clears: clears, fable: fable, expiry: 30)
        future["starts_at"] = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(10))
        var unusable = self.grant("synthetic-unusable", clears: clears, fable: fable, expiry: 1)
        unusable["usable_now"] = false
        let different = switch kind {
        case .full:
            self.grant("synthetic-wrong-kind", clears: clears, fable: true, expiry: 20)
        case .weekly, .fable:
            self.grant("synthetic-wrong-kind", clears: ["five_hour", "seven_day"], expiry: 20)
        case .session:
            self.grant("synthetic-wrong-kind", clears: ["seven_day"], expiry: 20)
        case .any:
            self.grant("synthetic-other-kind", clears: ["seven_day"], expiry: 100)
        }
        let inventory = try self.inventory([later, paused, expired, future, unusable, different, earliest])
        let requests = Requests()
        let result = await ClaudeResetRedeemer.redeem(
            kind: kind, wantedVPN: "off", expectedAccount: "synthetic-a", now: { self.now }, vpnState: { "off" },
            loadSession: { .success(self.session) },
            send: { request in
                await requests.append(request)
                if request.url?.path == "/api/account" { return (200, Data(#"{"uuid":"synthetic-a"}"#.utf8)) }
                if request.httpMethod == "GET" { return (200, inventory) }
                return (200, Data("""
                {"reset":true,"result":"reset","reason":"synthetic-first",                "grant_id":"synthetic-first","sessionKey":"synthetic-cookie",                "cleared":["five_hour","synthetic-first"],"resets_left":2}
                """.utf8))
            })

        let sent = await requests.values
        #expect(sent.map(\.httpMethod) == ["GET", "GET", "POST"])
        #expect(sent.dropFirst().first?.url?.query == "cedar_ember=1")
        let post = try #require(sent.last)
        #expect(post.url?.path == "/api/organizations/synthetic-org/reset_rate_limits")
        #expect(post.value(forHTTPHeaderField: "Cookie") == "sessionKey=synthetic-cookie")
        #expect(post.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(post.value(forHTTPHeaderField: "Accept") == "application/json")
        let body = try #require(post.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json["program"] == "cedar_ember")
        #expect(json["grant_id"] == "synthetic-first")
        let requestID = try #require(json["request_id"])
        #expect(UUID(uuidString: requestID) != nil)
        #expect(requestID == requestID.lowercased())
        #expect(result.ok && result.reset && result.cleared == ["five_hour"] && result.resetsLeft == 2)
        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!output.contains("synthetic"))
        #expect(!output.contains("grant_id"))
        #expect(!output.contains("sessionKey"))
    }

    @Test
    func `requires at limit even with usable now and never posts when blocked`() async throws {
        var grant = self.grant("synthetic-at-limit", clears: ["five_hour"], expiry: 60)
        grant["use_requires_limit"] = true
        grant["usable_now"] = true
        let inventory = try self.inventory([grant], atLimit: false)
        let result = await ClaudeResetRedeemer.redeem(
            kind: .session, wantedVPN: "off", now: { self.now }, vpnState: { "off" },
            loadSession: { .success(self.session) },
            send: { request in
                #expect(request.httpMethod == "GET")
                return (200, inventory)
            })
        #expect(result.status == .requiresLimit)
        #expect(!result.ok)
    }

    @Test(arguments: ["synthetic-a", "synthetic-b"])
    func `checks the server account before reading credits and aborts a changed cookie file`(owner: String) async throws {
        let inventory = try self.inventory([self.grant("synthetic-credit", clears: ["five_hour"], expiry: 60)])
        var requests: [String] = []
        let result = await ClaudeResetRedeemer.redeem(
            kind: .session, wantedVPN: "off", expectedAccount: "synthetic-a",
            now: { self.now }, vpnState: { "off" }, loadSession: { .success(self.session) },
            sessionStillMatches: { false },
            send: { request in
                requests.append(request.url?.path ?? "")
                #expect(request.httpMethod == "GET")
                if request.url?.path == "/api/account" {
                    return (200, Data("{\"uuid\":\"\(owner)\"}".utf8))
                }
                return (200, inventory)
            })
        #expect(result.status == .accountChanged)
        #expect(requests == (owner == "synthetic-a" ? ["/api/account", "/api/organizations/synthetic-org/usage"]
            : ["/api/account"]))
    }

    @Test(arguments: [1, 2, 3])
    func `fails closed if VPN has changed at any guard`(failingGuard: Int) async throws {
        let inventory = try self.inventory([self.grant("synthetic-credit", clears: ["five_hour"], expiry: 60)])
        var checks = 0
        var loaded = false
        var requests: [String?] = []
        let result = await ClaudeResetRedeemer.redeem(
            kind: .session, wantedVPN: "on", now: { self.now },
            vpnState: {
                checks += 1
                return checks == failingGuard ? "foreign" : "on"
            },
            loadSession: {
                loaded = true
                return .success(self.session)
            },
            send: { request in
                requests.append(request.httpMethod)
                return (200, inventory)
            })
        #expect(result.status == .vpnMismatch)
        #expect(checks == failingGuard)
        #expect(loaded == (failingGuard > 1))
        #expect(requests == (failingGuard == 3 ? ["GET"] : []))
    }

    private func grant(
        _ id: String, clears: [String], fable: Bool = false, expiry: TimeInterval, paused: Bool = false) -> [String: Any]
    {
        [
            "id": id, "clears": clears, "gives_back_weekly": fable, "resets_left": 1, "paused": paused,
            "ends_at": ISO8601DateFormatter().string(from: self.now.addingTimeInterval(expiry)),
        ]
    }

    private func inventory(_ grants: [[String: Any]], atLimit: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "cedar_ember": ["eligible": true, "at_limit": atLimit, "grants": grants],
        ])
    }

    private actor Requests {
        var values: [URLRequest] = []
        func append(_ request: URLRequest) { self.values.append(request) }
    }
}
