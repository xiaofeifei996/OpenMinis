import Foundation

/// One-time device binding for a freshly signed-in Raccoon (小浣熊) session.
///
/// The gateway binds a session to ONE device record. A session that was never
/// bound reads as `session_without_bound_device` (`trusted=false`), and a chat
/// request from it looks like "an untrusted stranger session calling models" —
/// the shape that earns `200108` / `200109`.
///
/// This is the ONLY place that binds, and it binds at most once per session,
/// because binding twice is worse than not binding at all: the upstream assigns
/// its own device id on the first bind, and a second bind carrying a different
/// id is judged `device_session_mismatch`, after which every bind and heartbeat
/// answers 400 — the account is permanently locked out of device trust.
///
/// So the rule is: read `user_info` first and bind ONLY when the upstream
/// itself says the session is unbound. `suspicious` (already bound to another
/// device) is never touched — that state has no self-heal and binding just
/// burns a request.
enum RaccoonDeviceBinding {
    /// `GET /api/web/auth/v1/user_info` — the only trustworthy source for the
    /// session's device state.
    static let userInfoPath = "/api/web/auth/v1/user_info"
    /// `POST /api/web/auth/v1/devices_current_bind`
    static let bindPath = "/api/web/auth/v1/devices_current_bind"

    enum BindState: String {
        case bound, unbound, suspicious, unknown
    }

    struct Session: Sendable {
        let state: BindState
        let boundDeviceID: String?
    }

    /// Read the session's device state. Never throws: a failed probe means
    /// "unknown", and unknown must NOT trigger a bind.
    static func readSession(token: String, origin: String, urlSession: URLSession) async -> Session {
        var request = URLRequest(url: URL(string: origin + userInfoPath)!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(RaccoonOAuthFlow.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (key, value) in RaccoonDeviceIdentity.clientHeaders(
            deviceID: RaccoonDeviceIdentity.deviceID(userID: RaccoonJWT.userID(token))
        ) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, _) = try? await urlSession.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Session(state: .unknown, boundDeviceID: nil)
        }
        let payload = (json["data"] as? [String: Any]) ?? json
        guard let device = payload["trusted_device"] as? [String: Any] else {
            return Session(state: .unknown, boundDeviceID: nil)
        }
        let rawState = (device["device_bind_state"] as? String)?.lowercased() ?? ""
        let boundDeviceID = device["device_id"] as? String
        if device["needs_relogin"] as? Bool == true || rawState == "suspicious" {
            return Session(state: .suspicious, boundDeviceID: nil)
        }
        if rawState == "unbound" || device["needs_bind"] as? Bool == true {
            return Session(state: .unbound, boundDeviceID: nil)
        }
        if rawState == "bound" || device["bound"] as? Bool == true {
            return Session(state: .bound, boundDeviceID: boundDeviceID)
        }
        return Session(state: .unknown, boundDeviceID: nil)
    }

    /// Bind the session to the derived device id — once, and only when the
    /// upstream reported `unbound`. Returns the device id the CHAT request
    /// should announce (always the derived one: sending the record id on chat
    /// is itself judged `device_session_mismatch`).
    ///
    /// Field names and enum values are the upstream's contract; the two that
    /// are easy to get wrong are `client_device_id_source`, which wants the
    /// literal `"web"` and not the id, and `push_permission`, which only
    /// accepts `"denied"`.
    @discardableResult
    static func bindIfNeeded(
        token: String,
        origin: String,
        session urlSession: URLSession
    ) async -> String {
        let derived = RaccoonDeviceIdentity.deviceID(userID: RaccoonJWT.userID(token))
        let current = await readSession(token: token, origin: origin, urlSession: urlSession)
        guard current.state == .unbound else { return derived }

        var request = URLRequest(url: URL(string: origin + bindPath)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(RaccoonOAuthFlow.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (key, value) in RaccoonDeviceIdentity.clientHeaders(deviceID: derived) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let body: [String: Any] = [
            "application": "web",
            "client_device_id": derived,
            "client_device_id_source": "web",
            "client_platform": RaccoonDeviceIdentity.platform,
            "client_version": RaccoonDeviceIdentity.clientVersion,
            "device_name": "iPhone",
            "os": "iOS",
            "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
            "push_permission": "denied",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        // Best effort: a failed bind must never fail sign-in, and must never be
        // retried (a retry is the second bind that locks the account).
        _ = try? await urlSession.data(for: request)
        return derived
    }
}
