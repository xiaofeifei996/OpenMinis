import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UIKit) && canImport(SafariServices)
import UIKit
import SafariServices
#endif

/// WorkBuddy China browser-login flow.
///
/// This is the native client-side half of WorkBuddy's plugin login protocol.
/// Tokens and account metadata must be persisted by the caller in Keychain;
/// this type deliberately does not store credentials or log secrets.
enum WorkBuddyChinaOAuthFlow {
    static let endpoint = URL(string: "https://copilot.tencent.com")!
    static let userAgent = "WorkBuddy/5.5.6"
    static let signInTimeout: TimeInterval = 5 * 60

    private static let logger = AppLogger(category: "WorkBuddyCatalog")

    struct LoginState: Sendable {
        let state: String
        let authorizationURL: URL
    }

    struct Token: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int?
        let expiresAt: Double?
        let refreshExpiresIn: Int?
        let refreshExpiresAt: Double?
        let domain: String?
        let tokenType: String?
    }

    enum FlowError: LocalizedError {
        case invalidResponse
        /// Status only, never a raw HTTP response body.
        case http(status: Int)
        case server(code: Int, message: String)
        case timeout
        case missingToken
        case emptyModelCatalog

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "WorkBuddy returned an invalid response."
            case .http(let status): return "WorkBuddy request failed (HTTP \(status))."
            case .server(_, let message): return message
            case .timeout: return "WorkBuddy sign-in timed out. Please try again."
            case .missingToken: return "WorkBuddy sign-in completed without an access token."
            case .emptyModelCatalog: return "WorkBuddy login succeeded, but /v3/config returned no usable model IDs. Check the account's model permissions and the returned catalog format."
            }
        }
    }

    /// Request a short-lived state and browser authorization URL.
    static func begin(region: WorkBuddyRegion = .china, session: URLSession = .shared) async throws -> LoginState {
        let payload = try await requestJSON(
            path: "/v2/plugin/auth/state?platform=\(region.pluginPlatform)",
            method: "POST",
            headers: [
                "X-No-Authorization": "true",
                "X-No-User-Id": "true",
                "X-No-Enterprise-Id": "true",
                "X-No-Department-Info": "true"
            ],
            body: Data("{}".utf8),
            base: URL(string: region.pluginHost),
            region: region,
            session: session
        )
        guard let state = payload["state"] as? String,
              let rawURL = payload["authUrl"] as? String,
              var components = URLComponents(string: rawURL) else {
            throw FlowError.invalidResponse
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "version", value: "2.0.0"))
        items.append(URLQueryItem(name: "loginSessionId", value: UUID().uuidString))
        components.queryItems = items
        guard let url = components.url else { throw FlowError.invalidResponse }
        return LoginState(state: state, authorizationURL: url)
    }

    /// Poll the token endpoint while the user authorizes in the browser.
    /// WorkBuddy business code 11217 means authorization is still pending.
    static func pollToken(
        for login: LoginState,
        timeout: TimeInterval = signInTimeout,
        region: WorkBuddyRegion = .china,
        session: URLSession = .shared,
        onPending: (() -> Void)? = nil
    ) async throws -> Token {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try Task.checkCancellation()
            do {
                let payload = try await requestJSON(
                    path: "/v2/plugin/auth/token?state=\(Self.encodeQueryValue(login.state))",
                    method: "GET",
                    headers: [
                        "X-No-Authorization": "true",
                        "X-No-User-Id": "true",
                        "X-No-Enterprise-Id": "true",
                        "X-No-Department-Info": "true"
                    ],
                    body: nil,
                    base: URL(string: region.pluginHost),
                    region: region,
                    session: session
                )
                guard let access = payload["accessToken"] as? String, !access.isEmpty else {
                    throw FlowError.missingToken
                }
                return Token(
                    accessToken: access,
                    refreshToken: payload["refreshToken"] as? String,
                    expiresIn: Self.seconds(payload["expiresIn"]),
                    expiresAt: Self.timestamp(payload["expiresAt"]),
                    refreshExpiresIn: Self.seconds(payload["refreshExpiresIn"]),
                    refreshExpiresAt: Self.timestamp(payload["refreshExpiresAt"]),
                    domain: payload["domain"] as? String,
                    tokenType: payload["tokenType"] as? String
                )
            } catch let error as FlowError {
                if case .server(let code, _) = error, code == 11217 {
                    onPending?()
                    continue
                }
                throw error
            }
        }
        throw FlowError.timeout
    }

    /// Present WorkBuddy authorization in an in-app Safari sheet instead of leaving the app.
    struct Account: Sendable {
        let userID: String
        let nickname: String?
        let phoneNumber: String?
        let domain: String?
        let enterpriseID: String?
        let accountType: String?
    }

    /// Waits for the browser login to be approved and retrieves the account
    /// identity needed by WorkBuddy's request headers.
    static func pollAccount(
        for login: LoginState,
        accessToken: String,
        domain: String?,
        timeout: TimeInterval = signInTimeout,
        region: WorkBuddyRegion = .china,
        session: URLSession = .shared,
        onPending: (() -> Void)? = nil
    ) async throws -> Account {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try Task.checkCancellation()
            do {
                var headers = [
                    "Authorization": "Bearer \(accessToken)",
                    "X-No-User-Id": "true",
                    "X-No-Enterprise-Id": "true"
                ]
                headers["X-Domain"] = domain ?? region.domain
                let payload = try await requestJSON(
                    path: "/v2/plugin/login/account?state=\(Self.encodeQueryValue(login.state))",
                    method: "GET",
                    headers: headers,
                    body: nil,
                    base: URL(string: region.pluginHost),
                    region: region,
                    session: session
                )
                guard let uid = payload["uid"] as? String, !uid.isEmpty else {
                    throw FlowError.invalidResponse
                }
                let accountType = (payload["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var enterpriseID = (payload["enterpriseId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if (enterpriseID ?? "").isEmpty, let accountType, !accountType.isEmpty, accountType.lowercased() != "personal" {
                    // Some enterprise accounts omit enterpriseId from /login/account.
                    if let listed = try? await requestJSON(
                        path: "/v2/plugin/accounts", method: "GET", headers: headers, body: nil,
                        base: URL(string: region.pluginHost), region: region, session: session) {
                        let accounts = listed["accounts"] as? [[String: Any]] ?? []
                        let matching = accounts.filter {
                            ($0["uid"] as? String) == uid && !(($0["enterpriseId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
                        }
                        let sameType = matching.filter { (($0["type"] as? String)?.lowercased() ?? "") == accountType.lowercased() }
                        let lastUsed = matching.filter { entry in
                            let value = entry["lastLogin"]
                            if value == nil || value is NSNull { return false }
                            if let text = value as? String { return !text.isEmpty }
                            if let number = value as? NSNumber { return number.doubleValue != 0 }
                            return true
                        }
                        var selected: [String: Any]?
                        if sameType.count == 1 { selected = sameType[0] }
                        else if lastUsed.count == 1 { selected = lastUsed[0] }
                        else if matching.count == 1 { selected = matching[0] }
                        enterpriseID = selected?["enterpriseId"] as? String
                    }
                }
                return Account(
                    userID: uid,
                    nickname: payload["nickname"] as? String,
                    phoneNumber: payload["phoneNumber"] as? String,
                    domain: payload["domain"] as? String ?? domain,
                    enterpriseID: (enterpriseID ?? "").isEmpty ? nil : enterpriseID,
                    accountType: accountType
                )
            } catch let error as FlowError {
                if case .server(let code, _) = error, code == 12151 {
                    onPending?()
                    continue
                }
                throw error
            }
        }
        throw FlowError.timeout
    }

    /// Exchanges a saved refresh token for a new access token.
    /// Callers should replace the Keychain values only after this succeeds.
    static func refreshToken(
        _ refreshToken: String,
        domain: String?,
        enterpriseID: String? = nil,
        region: WorkBuddyRegion = .china,
        session: URLSession = .shared
    ) async throws -> Token {
        var headers = [
            "X-Refresh-Token": refreshToken,
            "X-Auth-Refresh-Source": "plugin"
        ]
        headers["X-Domain"] = domain ?? region.domain
        if let enterpriseID, !enterpriseID.isEmpty {
            headers["X-Enterprise-Id"] = enterpriseID
            headers["X-Tenant-Id"] = enterpriseID
        }
        let payload = try await requestJSON(
            path: "/v2/plugin/auth/token/refresh",
            method: "POST",
            headers: headers,
            body: Data("{}".utf8),
            base: URL(string: region.pluginHost),
            region: region,
            session: session
        )
        guard let access = payload["accessToken"] as? String, !access.isEmpty else {
            throw FlowError.missingToken
        }
        return Token(
            accessToken: access,
            refreshToken: payload["refreshToken"] as? String,
            expiresIn: Self.seconds(payload["expiresIn"]),
            expiresAt: Self.timestamp(payload["expiresAt"]),
            refreshExpiresIn: Self.seconds(payload["refreshExpiresIn"]),
            refreshExpiresAt: Self.timestamp(payload["refreshExpiresAt"]),
            domain: payload["domain"] as? String ?? domain,
            tokenType: payload["tokenType"] as? String
        )
    }

    private static func fetchCatalogPayload(
        accessToken: String,
        userID: String?,
        domain: String?,
        enterpriseID: String?,
        region: WorkBuddyRegion,
        session: URLSession
    ) async throws -> [String: Any] {
        let common: [String: String] = [
            "Authorization": "Bearer \(accessToken)",
            "X-Product": "SaaS",
            "X-IDE-Type": region.ideName,
            "X-IDE-Name": region.ideName,
            "X-IDE-Version": region.clientVersion,
            "X-Requested-With": "XMLHttpRequest",
            "X-Agent-Intent": "craft",
            "X-Agent-Purpose": "conversation",
            "User-Agent": region.userAgent,
            "Accept": "application/json",
            "Accept-Language": region.acceptLanguage,
        ]
        let domainHeader = (domain?.isEmpty == false ? domain! : region.domain)
        let identity: [String: String] = (userID.map { ["X-User-Id": $0] } ?? [:])
            .merging(enterpriseID.map { ["X-Enterprise-Id": $0, "X-Tenant-Id": $0] } ?? [:]) { _, new in new }
        let withIdentity = common.merging(["X-Domain": domainHeader]) { _, new in new }
            .merging(identity) { _, new in new }
        let withDomain = common.merging(["X-Domain": domainHeader]) { _, new in new }

        // Widest → narrowest. Duplicates dropped so an instance that never
        // stored identity data does not pay for a second identical request.
        var ladder: [[String: String]] = []
        for candidate in [withIdentity, withDomain, common]
        where !ladder.contains(where: { $0 == candidate }) {
            ladder.append(candidate)
        }

        let url = URL(string: region.catalogBase)
        var lastError: Error = FlowError.invalidResponse
        for (index, headers) in ladder.enumerated() {
            do {
                return try await requestJSON(
                    path: "/v3/config",
                    method: "GET",
                    headers: headers,
                    body: nil,
                    base: url,
                    region: region,
                    session: session
                )
            } catch FlowError.http(let status) where status == 401 || status == 403 {
                lastError = FlowError.http(status: status)
                logger.warning("[ModelList] WorkBuddy catalog rejected attempt \(index + 1)/\(ladder.count) with HTTP \(status); stepping down identity headers")
            }
        }
        throw lastError
    }

    /// Fetch the same account-scoped model catalog used by WorkBuddy's picker.
    /// WorkBuddy returns model IDs in agents[].models, with display metadata in models[].
    static func fetchModels(
        accessToken: String,
        userID: String? = nil,
        domain: String? = nil,
        enterpriseID: String? = nil,
        region: WorkBuddyRegion = .china,
        session: URLSession = .shared
    ) async throws -> [LLMModel] {
        let payload = try await fetchCatalogPayload(
            accessToken: accessToken,
            userID: userID,
            domain: domain,
            enterpriseID: enterpriseID,
            region: region,
            session: session
        )

        let agents = payload["agents"] as? [[String: Any]] ?? []
        let details = payload["models"] as? [[String: Any]] ?? []

        // The catalog has varied between CLI and IDE responses. Prefer the
        // CLI agent when present, but do not turn a valid catalog with a
        // differently named agent into the misleading "no API key" error.
        let cliAgent = agents.first {
            ($0["name"] as? String)?.lowercased() == "cli"
        }
        let agentIDs = (cliAgent == nil ? agents : [cliAgent!]).flatMap { agent -> [String] in
            if let ids = agent["models"] as? [String] { return ids }
            if let models = agent["models"] as? [[String: Any]] {
                return models.compactMap { ($0["id"] ?? $0["name"]) as? String }
            }
            return []
        }
        let detailIDs = details.compactMap { ($0["id"] ?? $0["name"]) as? String }
        let candidates = agentIDs.isEmpty ? detailIDs : agentIDs

        var seen = Set<String>()
        let models = candidates.compactMap { rawID -> LLMModel? in
            let id = rawID.hasPrefix("models/") ? String(rawID.dropFirst(7)) : rawID
            guard !id.isEmpty, id.count <= 256, seen.insert(id).inserted else { return nil }
            let detail = details.first {
                (($0["id"] ?? $0["name"]) as? String) == rawID
                    || (($0["id"] ?? $0["name"]) as? String) == id
            } ?? [:]
            let displayName = (detail["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let reasoning = detail["reasoning"] as? [String: Any]
            let supportsReasoning = !(reasoning?["supportedEfforts"] as? [String] ?? []).isEmpty
            let contextWindow = (detail["maxInputTokens"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? 168_000
            return LLMModel(
                id: id,
                displayName: displayName,
                provider: "WorkBuddy 中国版",
                modalityOverride: .textOnly,
                contextWindow: contextWindow,
                supportsReasoning: supportsReasoning
            )
        }
        guard !models.isEmpty else { throw FlowError.emptyModelCatalog }
        return models
    }

    #if canImport(UIKit) && canImport(SafariServices)
    @MainActor
    static func openAuthorizationPage(_ login: LoginState) {
        guard let presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: \.isKeyWindow)?
            .rootViewController else {
            UIApplication.shared.open(login.authorizationURL)
            return
        }

        var topController = presenter
        while let presented = topController.presentedViewController {
            topController = presented
        }
        let safari = SFSafariViewController(url: login.authorizationURL)
        safari.dismissButtonStyle = .close
        topController.present(safari, animated: true)
    }
    #endif

    /// WorkBuddy may return lifetimes in seconds or absolute expiry timestamps.
    /// Normalize absolute millisecond timestamps before persisting them.
    private static func seconds(_ value: Any?) -> Int? {
        guard let number = numericValue(value), number > 0 else { return nil }
        if number > 1_000_000_000_000 {
            return max(0, Int(number / 1000 - Date().timeIntervalSince1970))
        }
        return Int(number)
    }

    private static func timestamp(_ value: Any?) -> Double? {
        guard let number = numericValue(value), number > 0 else { return nil }
        return number > 1_000_000_000_000 ? number / 1000 : number
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    /// Percent-encode opaque query values without leaving reserved delimiters
    /// such as &, +, and = unescaped. urlQueryAllowed leaves some untouched.
    private static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func requestJSON(
        path: String,
        method: String,
        headers: [String: String],
        body: Data?,
        base: URL? = nil,
        region: WorkBuddyRegion = .china,
        session: URLSession
    ) async throws -> [String: Any] {
        guard let url = URL(string: path, relativeTo: base ?? endpoint) else {
            throw FlowError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The plugin endpoints are fingerprinted on the client: the
        // international build serves them from its own origin and rejects a
        // request whose UA does not name its platform segment. The China build
        // keeps the plain `WorkBuddy/<v>` UA it has always sent.
        // China keeps exactly the request it has always sent — it is the path
        // that is known to work, and adding headers to it would be an
        // unforced change. The international build is fingerprinted on the
        // origin it was served from, so it gets both.
        if region == .international {
            request.setValue(region.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(region.pluginHost, forHTTPHeaderField: "Origin")
            request.setValue(region.pluginHost + "/", forHTTPHeaderField: "Referer")
        } else {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FlowError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            throw FlowError.http(status: http.statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FlowError.invalidResponse
        }
        let code: Int
        if let number = json["code"] as? NSNumber {
            code = number.intValue
        } else if let text = json["code"] as? String, let parsed = Int(text) {
            code = parsed
        } else {
            code = 0
        }
        guard code == 0 else {
            throw FlowError.server(code: code, message: (json["msg"] as? String) ?? "WorkBuddy request failed.")
        }
        if let data = json["data"] as? [String: Any] { return data }
        return json
    }
}
