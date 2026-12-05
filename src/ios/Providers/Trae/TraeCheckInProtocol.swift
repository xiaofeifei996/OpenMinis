import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Wire reference: shared/sign-backup/sign.py:137-174, NOT an official schema;
/// it is a project-local script reference, not the actual dashboard source.
/// Its status `credits` value is retained internally but never treated as a
/// balance, remaining quota, or today's reward.
enum TraeCheckInProtocol {
    enum Endpoint: String, Sendable { case status, claim }
    struct Reply: Sendable {
        let status: Int
        let data: Data
    }
    struct Status: Sendable {
        let checkedIn: Bool
        /// Check-in status response value; not an entitlement balance,
        /// remaining quota, or today's reward.
        let reportedCredits: Double?
    }
    enum Failure: Error, Equatable, Sendable {
        case authentication, unsupportedAccount, network, offline, timeout, tls, server, invalidResponse, unconfirmed
    }

    /// Only fixed categories cross into presentation. Never inspect/reflect
    /// NSError userInfo (which may contain URLs, headers or response bodies).
    static func failure(_ error: Error) -> Failure? {
        if error is CancellationError { return nil }
        if let failure = error as? Failure { return failure }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return nil
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
                 .internationalRoamingOff, .callIsActive: return .offline
            case .timedOut: return .timeout
            case .secureConnectionFailed, .serverCertificateHasBadDate,
                 .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired: return .tls
            default: return .network
            }
        }
        return .network
    }
    struct Credential: Sendable {
        let token: String
        let deviceID: String
        let site: String
        let gate: String
        let apiOrigin: String

        /// Only the native CN OAuth tuple is mapped. No pasted manual-oauth
        /// token, derived device id, legacy missing site, or international fallback.
        var eligible: Bool {
            site == "china"
                && ["https://api.trae.cn", "https://api.trae.com.cn"].contains(gate)
                && apiOrigin == "https://trae-api-cn.mchost.guru"
                && Self.headerValue(token) && Self.headerValue(deviceID)
                && !token.contains(" ") && !token.hasPrefix("Bearer")
                && !token.hasPrefix("Cloud-IDE-JWT")
        }
        private static func headerValue(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { $0 >= 33 && $0 <= 126 }
        }
    }

    static func request(_ endpoint: Endpoint, credential: Credential) throws -> URLRequest {
        guard credential.eligible else { throw Failure.unsupportedAccount }
        // Endpoint enum, not an arbitrary path/origin: no custom host forwarding.
        let url = URL(string: "https://api.trae.cn/trae/api/v2/ug/checkin_credits/" + endpoint.rawValue)!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"req_source\":2}".utf8)
        request.httpShouldHandleCookies = false
        for (key, value) in [
            "Authorization": "Cloud-IDE-JWT " + credential.token,
            "x-app-type": "trae", "x-device-id": credential.deviceID,
            "x-user-region": "CN", "Origin": "https://www.trae.cn",
            "Referer": "https://www.trae.cn/", "User-Agent": "Mozilla/5.0",
            "Content-Type": "application/json", "Accept": "application/json",
        ] { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue == Double(number.intValue) else { return nil }
        return number.intValue
    }

    private static func object(_ reply: Reply) throws -> [String: Any] {
        if reply.status == 401 || reply.status == 403 { throw Failure.authentication }
        guard reply.data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any]
        else { throw Failure.invalidResponse }
        let nested = root["data"] as? [String: Any]
        for item in [root, nested].compactMap({ $0 }) {
            if integer(item["code"]) == 1001
                || (item["message"] as? String)?.lowercased().contains("authenticate") == true {
                throw Failure.authentication
            }
        }
        guard reply.status == 200 else { throw Failure.server }
        return root
    }

    static func status(_ reply: Reply) throws -> Status {
        let root = try object(reply)
        if let data = root["data"], !(data is [String: Any]) { throw Failure.invalidResponse }
        let body = root["data"] as? [String: Any] ?? root
        for item in [root, body] where item["code"] != nil {
            guard let code = integer(item["code"]) else { throw Failure.invalidResponse }
            guard code == 0 else { throw Failure.server }
        }
        guard let checked = body["checked_in"] as? NSNumber,
              CFGetTypeID(checked) == CFBooleanGetTypeID() else { throw Failure.invalidResponse }
        // Reject conflicting envelopes rather than choose a convenient truth.
        if root["data"] != nil, let outer = root["checked_in"] {
            guard let flag = outer as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  flag.boolValue == checked.boolValue else { throw Failure.invalidResponse }
        }
        // The backup script prints status.credits verbatim; no actual dashboard
        // source has been obtained. Accept only finite nonnegative JSON numbers; absent,
        // null, or malformed values stay unknown and never affect check-in.
        let reported: Double?
        if let value = body["credits"] as? NSNumber,
           CFGetTypeID(value) != CFBooleanGetTypeID(),
           value.doubleValue.isFinite, value.doubleValue >= 0 {
            reported = value.doubleValue
        } else { reported = nil }
        return Status(checkedIn: checked.boolValue, reportedCredits: reported)
    }

    static func checkedIn(_ reply: Reply) throws -> Bool {
        try status(reply).checkedIn
    }

    static func acceptedClaim(_ reply: Reply) throws {
        let root = try object(reply)
        // 9095 and every unknown code remain failures, never "already signed".
        guard let code = integer(root["code"]) else { throw Failure.invalidResponse }
        guard code == 0 else { throw Failure.server }
        if let data = root["data"] as? [String: Any], data["code"] != nil {
            guard integer(data["code"]) == 0 else { throw Failure.server }
        }
    }
}
