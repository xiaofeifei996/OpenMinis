import Foundation
import CryptoKit

/// Stable client-device identity for Raccoon (商汤「小浣熊」) chat requests.
///
/// Why this exists: the gateway binds a login session to ONE device record
/// (`POST /api/web/auth/v1/devices_current_bind`). A chat request that does not
/// announce which device it belongs to looks like "a trusted device, plus a
/// stranger session calling models" — which is exactly the shape the vendor's
/// risk control flags. The upstream answers it with HTTP 429 carrying business
/// code `200108` / `200109` and a body reading "检测到异常调用或非官方客户端访问，
/// 账号已临时限制使用" — a multi-hour ACCOUNT-level restriction, not a rate limit.
/// The same root cause is documented independently by the Coding2API Raccoon
/// client ("聊天请求必须带设备头，缺了才是这两码的主因，不是并发也不是频率"), and
/// the official iOS bundle builds `X-Client-Platform` / `X-Client-Version` /
/// `X-Client-Device-ID` from a runtime adapter on every request.
///
/// Two rules keep this from doing more harm than good:
///
///   * the id must be **stable per account**. A random id per launch means
///     "same account, new device" every time — a different red flag. It is
///     derived from the account id, so it survives restarts and reinstalls.
///   * the id must be **≤ 64 characters**: the bind endpoint answers
///     `500 value too long for type character varying(64)`, the bind fails
///     silently, and the session stays unbound forever.
///
/// Nothing here impersonates the vendor's own build: `clientVersion` is this
/// app's real bundle version, never a copied vendor version string.
enum RaccoonDeviceIdentity {
    /// Platform label sent on chat, bind and heartbeat requests.
    ///
    /// It must be the SAME value on all three, because the gateway compares
    /// them: two different platforms look like two devices, which voids the
    /// binding. `desktop-windows` is kept because the sign-in leg
    /// (`login_source=desktop`, see `RaccoonOAuthFlow.begin()`) is the desktop
    /// client's authorization flow, so the session genuinely belongs to a
    /// desktop client.
    static let platform = "desktop-windows"

    /// Client version announced on the wire — this app's own marketing
    /// version, so the header is honest about what the caller is.
    static var clientVersion: String {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? ""
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        if short.isEmpty { return "1.0.0.0" }
        return build.isEmpty ? short : "\(short).\(build)"
    }

    /// A stable, ≤ 64-character device id for `userID`.
    ///
    /// The shape matches what the upstream sees from its own clients
    /// (`dev<hex>-<uuid>`), but every byte is derived from the account id:
    /// `dev` (3) + 16 hex + `-` (1) + 36 uuid = 56 characters.
    static func deviceID(userID: String?) -> String {
        let account = (userID?.isEmpty == false) ? userID! : "anonymous"
        let digest = SHA256.hash(data: Data("raccoon-device:\(account)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let t = Array(hex)
        let uuidLike = String(t[0..<8]) + "-" + String(t[8..<12]) + "-" + String(t[12..<16])
            + "-" + String(t[16..<20]) + "-" + String(t[20..<32])
        return "dev" + String(t[0..<16]) + "-" + uuidLike
    }

    /// The client-identity header block shared by chat, bind and heartbeat.
    ///
    /// An empty `deviceID` means "we do not know the account yet" — then the
    /// device headers are omitted entirely rather than sent with a placeholder,
    /// because a placeholder is a device that never existed.
    static func clientHeaders(deviceID: String) -> [String: String] {
        guard !deviceID.isEmpty else { return [:] }
        return [
            "X-Client-Platform": platform,
            "X-Client-Version": clientVersion,
            "X-Client-Device-ID": deviceID,
        ]
    }
}
