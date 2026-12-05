import Foundation

/// Only typed, explicit authentication rejection asks the user to sign in.
/// No server message, response body or localizedDescription reaches check-in UI.
enum WorkBuddyCheckInOAuthError {
    static func failure(_ error: Error) throws -> WorkBuddyCheckInEngine.Failure {
        if error is CancellationError { throw CancellationError() }
        if let url = error as? URLError {
            if url.code == .cancelled { throw CancellationError() }
            return .network
        }
        if let manager = error as? WorkBuddyChinaOAuthManager.ManagerError {
            switch manager {
            case .notSignedIn, .refreshExpired: return .authentication
            }
        }
        if let flow = error as? WorkBuddyChinaOAuthFlow.FlowError {
            switch flow {
            case .http(let status):
                return status == 401 || status == 403 ? .authentication : .server
            case .server(let code, _):
                // Same explicit business authentication codes as billing, plus
                // permission denial. Unknown codes are not evidence of expiry.
                return [1001, 401, 403, 11201].contains(code) ? .authentication : .server
            case .timeout: return .network
            case .invalidResponse, .missingToken, .emptyModelCatalog: return .invalidResponse
            }
        }
        return .invalidResponse
    }
}
