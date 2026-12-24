import Foundation
import CloudDriveStorage

private struct OAuthRegressionFailed: Error { let reason: String }
private func oauthRequire(_ condition: Bool, _ reason: String) throws {
    guard condition else { throw OAuthRegressionFailed(reason: reason) }
}

func runCloudOAuthRegressionTests() async throws {
    for provider in CloudOAuthProvider.allCases {
        let attempt = try CloudOAuthAuthorization(provider: provider, clientID: "synthetic-client")
        let second = try CloudOAuthAuthorization(provider: provider, clientID: "synthetic-client")
        try oauthRequire(attempt.state != second.state, "state must be unique")
        let params = URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
        func get(_ key: String) -> String? { params.first { $0.name == key }?.value }
        try oauthRequire(get("code_challenge_method") == "S256", "PKCE must use S256")
        try oauthRequire(get("code_challenge")?.count == 43, "PKCE challenge length")
        try oauthRequire(get("client_secret") == nil && get("code_verifier") == nil, "authorization URL cannot contain verifier or secret")
        try oauthRequire(get("redirect_uri") == provider.redirectURI.absoluteString, "redirect mismatch")
        var callback = URLComponents(url: provider.redirectURI, resolvingAgainstBaseURL: false)!
        callback.queryItems = [.init(name: "state", value: attempt.state), .init(name: "code", value: "fixture+code")]
        let validCode = try attempt.authorizationCode(from: callback.url!)
        try oauthRequire(validCode == "fixture+code", "callback code decoded incorrectly")
        let valid = callback
        callback.host = "example.com"
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "external host accepted")
        callback = valid; callback.queryItems!.append(.init(name: "state", value: attempt.state))
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "duplicate state accepted")
        callback = valid; callback.queryItems![0].value = second.state
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "wrong state accepted")
        callback = valid; callback.queryItems!.append(.init(name: "code", value: "other"))
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "duplicate code accepted")
        callback = valid; callback.queryItems!.append(.init(name: "error", value: "access_denied"))
        try oauthRequire(attempt.matchesCallback(callback.url!), "matching denied callback should terminate attempt")
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "error callback accepted")
        callback = valid; callback.path = "/other"
        try oauthRequire((try? attempt.authorizationCode(from: callback.url!)) == nil, "wrong path accepted")
    }
    print("✅ Native cloud OAuth PKCE and callback validation")
}
