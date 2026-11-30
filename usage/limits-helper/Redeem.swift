import Foundation

enum ClaudeResetKind: String, Sendable {
    case full, weekly, fable, session, any
}

enum ClaudeResetStatus: String, Error, Codable, Sendable {
    case reset
    case badArgs = "bad_args"
    case confirmationRequired = "confirmation_required"
    case vpnMismatch = "vpn_mismatch"
    case accountChanged = "account_changed"
    case noSessionCookie = "no_session_cookie"
    case noOrg = "no_org"
    case noCredit = "no_credit"
    case requiresLimit = "requires_limit"
    case authRejected = "auth_rejected"
    case rateLimited = "rate_limited"
    case httpError = "http_error"
    case unconfirmed
    case rejected
}

struct ClaudeResetResult: Encodable, Sendable {
    let ok: Bool
    let status: ClaudeResetStatus
    let reason: ClaudeResetStatus?
    let reset: Bool
    let cleared: [String]
    let resetsLeft: Int?

    init(_ status: ClaudeResetStatus, cleared: [String] = [], resetsLeft: Int? = nil) {
        self.ok = status == .reset
        self.status = status
        self.reason = self.ok ? nil : status
        self.reset = self.ok
        self.cleared = cleared
        self.resetsLeft = resetsLeft
    }
}

struct ClaudeResetSession: Sendable {
    let cookie: String
    let organization: String
}

enum ClaudeResetRedeemer {
    private struct Inventory: Decodable {
        let cedarEmber: Program?

        struct Program: Decodable {
            let eligible: Bool
            let atLimit: Bool?
            @LossyGrants var grants: [Grant]
        }
    }

    @propertyWrapper private struct LossyGrants: Decodable {
        var wrappedValue: [Grant]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var grants: [Grant] = []
            while !container.isAtEnd {
                let element = try container.superDecoder()
                if let grant = try? Grant(from: element) { grants.append(grant) }
            }
            self.wrappedValue = grants
        }
    }

    private struct Grant: Decodable {
        let id: String
        let type: String?
        let clears: [String]?
        let givesBackWeekly: Bool?
        let resetsLeft: Int
        let startsAt: Date?
        let endsAt: Date?
        let paused: Bool
        let usableNow: Bool?
        let useRequiresLimit: Bool?

        var kind: ClaudeResetKind? {
            if self.givesBackWeekly == true { return .fable }
            let session = self.clears?.contains("five_hour") == true
            let weekly = self.clears?.contains { $0 != "five_hour" } == true
            switch (session, weekly) {
            case (true, true): return .full
            case (false, true): return .weekly
            case (true, false): return .session
            case (false, false):
                switch self.type {
                case "full": return .full
                case "weekly": return .weekly
                case "session": return .session
                default: return nil
                }
            }
        }

        func isAvailable(at now: Date, for kind: ClaudeResetKind) -> Bool {
            let stamp = now.timeIntervalSince1970
            return !self.id.isEmpty && !self.paused && self.resetsLeft > 0
                && (self.startsAt?.timeIntervalSince1970 ?? -.infinity) <= stamp
                && (self.endsAt?.timeIntervalSince1970 ?? .infinity) > stamp
                && (kind == .any || self.kind == kind)
        }
    }

    private struct RequestBody: Encodable {
        let program = "cedar_ember"
        let grantId: String
        let requestId = UUID().uuidString.lowercased()
    }

    private struct ResponseBody: Decodable {
        let reset: Bool?
        let result: String?
        let reason: String?
        let cleared: [String]?
        let resetsLeft: Int?

        enum CodingKeys: String, CodingKey {
            case reset, result, reason, cleared, resetsLeft
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.reset = try? values.decode(Bool.self, forKey: .reset)
            self.result = try? values.decode(String.self, forKey: .result)
            self.reason = try? values.decode(String.self, forKey: .reason)
            self.cleared = try? values.decode([String].self, forKey: .cleared)
            self.resetsLeft = try? values.decode(Int.self, forKey: .resetsLeft)
        }
    }

    private struct Account: Decodable {
        let uuid: String
    }

    /// The session and raw grant handle stay within this operation. Output is built from fixed values.
    static func redeem(
        kind: ClaudeResetKind,
        wantedVPN: String,
        expectedAccount: String? = nil,
        now: () -> Date = Date.init,
        vpnState: () -> String,
        loadSession: () -> Result<ClaudeResetSession, ClaudeResetStatus>,
        sessionStillMatches: () -> Bool = { true },
        send: (URLRequest) async throws -> (Int, Data)) async -> ClaudeResetResult
    {
        guard wantedVPN == "on" || wantedVPN == "off" else { return .init(.badArgs) }
        guard vpnState() == wantedVPN else { return .init(.vpnMismatch) }
        let session: ClaudeResetSession
        switch loadSession() {
        case let .success(value): session = value
        case let .failure(status): return .init(status)
        }
        if let expectedAccount {
            // Claude Desktop reads this UUID from /api/account. It binds the decrypted cookie to
            // the selected account even if Cookies and config.json came from different switch steps.
            guard let url = URL(string: "https://claude.ai/api/account") else { return .init(.badArgs) }
            let request = Self.request(url: url, method: "GET", session: session, timeout: 8)
            guard vpnState() == wantedVPN else { return .init(.vpnMismatch) }
            guard let (status, data) = try? await send(request) else { return .init(.httpError) }
            guard (200..<300).contains(status) else { return .init(Self.httpFailure(status)) }
            guard let account = try? JSONDecoder().decode(Account.self, from: data),
                  account.uuid.caseInsensitiveCompare(expectedAccount) == .orderedSame
            else { return .init(.accountChanged) }
        }
        guard let organization = URL(string: "https://claude.ai/api/organizations/")?
            .appendingPathComponent(session.organization)
        else { return .init(.noOrg) }
        let usage = organization.appendingPathComponent("usage")
        guard var components = URLComponents(url: usage, resolvingAgainstBaseURL: false)
        else { return .init(.noOrg) }
        components.queryItems = [URLQueryItem(name: "cedar_ember", value: "1")]
        guard let usageURL = components.url else { return .init(.noOrg) }

        var request = Self.request(url: usageURL, method: "GET", session: session, timeout: 12)
        guard vpnState() == wantedVPN else { return .init(.vpnMismatch) }
        guard let (status, data) = try? await send(request) else { return .init(.httpError) }
        guard (200..<300).contains(status) else { return .init(Self.httpFailure(status)) }
        guard let program = try? Self.decoder().decode(Inventory.self, from: data).cedarEmber, program.eligible
        else { return .init(.noCredit) }

        let at = now()
        let matches = program.grants.filter { $0.isAvailable(at: at, for: kind) }
        let usable = matches.filter {
            $0.usableNow != false && ($0.useRequiresLimit != true || program.atLimit == true)
        }
        guard let grant = usable.min(by: {
            ($0.endsAt?.timeIntervalSince1970 ?? .infinity) < ($1.endsAt?.timeIntervalSince1970 ?? .infinity)
        }) else {
            let needsLimit = program.atLimit != true && matches.contains { $0.useRequiresLimit == true }
            return .init(needsLimit ? .requiresLimit : .noCredit)
        }

        request = Self.request(
            url: organization.appendingPathComponent("reset_rate_limits"),
            method: "POST",
            session: session)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let body = try? encoder.encode(RequestBody(grantId: grant.id)) else { return .init(.badArgs) }
        request.httpBody = body

        guard sessionStillMatches() else { return .init(.accountChanged) }
        guard vpnState() == wantedVPN else { return .init(.vpnMismatch) }
        guard let (resetStatus, reply) = try? await send(request) else { return .init(.unconfirmed) }
        guard (200..<300).contains(resetStatus) else {
            return .init(resetStatus >= 500 ? .unconfirmed : Self.httpFailure(resetStatus))
        }
        return Self.sanitize(reply)
    }

    private static func request(
        url: URL, method: String, session: ClaudeResetSession, timeout: TimeInterval = 17) -> URLRequest
    {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("sessionKey=\(session.cookie)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if method == "POST" { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid reset grant date")
            }
            return date
        }
        return decoder
    }

    private static func httpFailure(_ status: Int) -> ClaudeResetStatus {
        switch status {
        case 401, 403: .authRejected
        case 429: .rateLimited
        default: .httpError
        }
    }

    private static func sanitize(_ data: Data) -> ClaudeResetResult {
        guard let reply = try? Self.decoder().decode(ResponseBody.self, from: data) else {
            return .init(.unconfirmed)
        }
        guard reply.reset == true || (reply.reset == nil && reply.result == "reset") else {
            let known: Set<ClaudeResetStatus> = [.requiresLimit, .noCredit, .rateLimited, .authRejected]
            if let status = [reply.result, reply.reason].compactMap({ $0.flatMap(ClaudeResetStatus.init(rawValue:)) })
                .first(where: known.contains)
            {
                return .init(status)
            }
            return .init(reply.reset == false ? .rejected : .unconfirmed)
        }
        let windows: Set<String> = [
            "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_overage_included", "fable",
        ]
        return .init(.reset, cleared: (reply.cleared ?? []).filter(windows.contains), resetsLeft: reply.resetsLeft)
    }
}

final class ClaudeResetRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}
