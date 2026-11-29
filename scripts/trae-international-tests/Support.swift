import Foundation

/// Minimal stand-in for the app error type while compiling the two real wire
/// files outside the Xcode target. Refusal tests assert only our fixed safe
/// classifications, never an upstream message or account-specific contents.
enum LLMError: LocalizedError {
    case providerError(message: String)

    var errorDescription: String? {
        switch self {
        case .providerError(let message): return message
        }
    }
}
