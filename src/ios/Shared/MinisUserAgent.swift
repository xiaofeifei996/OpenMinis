import Foundation
import UIKit

/// The app's default outbound User-Agent for LLM provider requests.
///
/// Without an explicit header, URLSession sends `Minis/<CFBundleVersion>
/// CFNetwork/… Darwin/…` — i.e. the **build number** (e.g. `Minis/1`), not the
/// marketing version users recognize. This helper produces a stable, readable
/// default that carries the marketing version (CFBundleShortVersionString),
/// e.g. `Minis/1.10 (iOS 26.5; iPhone)`.
///
/// Scope: applied as the DEFAULT only where a request would otherwise fall back
/// to the system UA AND the endpoint does not require an identity-locked UA. A
/// user-set per-provider custom UA still overrides it, and OAuth/CLI-gated
/// flows (Codex `codex_cli_rs/…`, Claude Code `claude-cli/…`, Gemini/Antigravity
/// CLI UAs) keep their required UA untouched.
enum MinisUserAgent {
    /// Cached because the components are process-constant. `nonisolated(unsafe)`
    /// is safe: the value is computed once from immutable bundle/device info and
    /// only ever read thereafter.
    nonisolated(unsafe) private static var cached: String?

    static var `default`: String {
        if let cached { return cached }
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let device = UIDevice.current
        let osVersion = device.systemVersion          // e.g. "26.5"
        let model = device.model                        // "iPhone" / "iPad"
        let ua = "Minis/\(version) (iOS \(osVersion); \(model))"
        cached = ua
        return ua
    }
}

/// [T-client-identity-presets] Known coding-client identities a relay may
/// whitelist. Picking one stores its UA string in the instance's existing
/// `customUserAgent` field (no schema change); "Minis default" stores nil.
/// Relays usually match only the token before the slash, so the version
/// part is not critical. Preset strings follow each client's public UA
/// shape where known; the rest use a plain `<name>/1.0` identifier.
enum ClientIdentityPreset: String, CaseIterable, Identifiable {
    case minisDefault
    case codexCLI
    case codexDesktop
    case openCode1
    case openCode2
    case claudeCode
    case deepSeekHarness
    case zCode
    case pi
    case omp
    case cursor
    case cline
    case rooCode
    case kiloCode
    case trae
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .minisDefault: return AppLocalized("Minis default")
        case .codexCLI: return "Codex CLI"
        case .codexDesktop: return "Codex Desktop / TUI / VS Code"
        case .openCode1: return "OpenCode (1.x)"
        case .openCode2: return "OpenCode (2.x)"
        case .claudeCode: return "Claude Code"
        case .deepSeekHarness: return "DeepSeek Harness"
        case .zCode: return "ZCode"
        case .pi: return "pi"
        case .omp: return "omp"
        case .cursor: return "Cursor"
        case .cline: return "Cline"
        case .rooCode: return "Roo Code"
        case .kiloCode: return "Kilo Code"
        case .trae: return "Trae"
        case .custom: return AppLocalized("Custom…")
        }
    }

    /// UA to store for this preset. nil = Minis default (no override);
    /// `.custom` has no fixed UA — the user types the full string.
    var userAgent: String? {
        switch self {
        case .minisDefault, .custom: return nil
        case .codexCLI: return "codex_cli_rs/0.179.0"
        case .codexDesktop: return "codex_desktop/1.0"
        case .openCode1: return "opencode/1.0.0"
        case .openCode2: return "opencode/2.0.0"
        case .claudeCode: return "claude-cli/2.0.0"
        case .deepSeekHarness: return "deepseek-harness/1.0"
        case .zCode: return "zcode/1.0"
        case .pi: return "pi/1.0"
        case .omp: return "omp/1.0"
        case .cursor: return "cursor/1.0"
        case .cline: return "cline/1.0"
        case .rooCode: return "roo-code/1.0"
        case .kiloCode: return "kilo-code/1.0"
        case .trae: return "trae/1.0"
        }
    }

    /// The preset a stored UA corresponds to: empty = Minis default,
    /// exact preset match = that preset, anything else = custom.
    static func matching(storedUA: String?) -> ClientIdentityPreset {
        guard let ua = storedUA?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty else {
            return .minisDefault
        }
        return allCases.first { $0.userAgent == ua } ?? .custom
    }
}
