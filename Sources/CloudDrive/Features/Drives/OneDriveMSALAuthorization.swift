import AppKit
import Foundation
import CloudDriveContracts
import CloudDriveStorage
#if canImport(MSAL)
import MSAL
#endif

/// The read-only protocol qualification flow uses the official Microsoft
/// Authentication Library for macOS. No refresh token is exported or stored by
/// CloudDrive. MSAL itself uses the signed app's private Keychain while signing
/// in; the newly acquired account cache is explicitly removed before handing
/// back the short-lived access token. This does not sign out the user's device
/// or other Microsoft applications.
enum OneDriveMSALAuthorizationError: Error {
    case existingAccountCache
    case cacheCleanupFailed
    case presentationUnavailable
    case authorizationInProgress
    case missingSDK
}

@MainActor
enum OneDriveMSALAuthorization {
    static let bundleID = "net.aabg.CloudDrive"
    static let redirectURI = URL(string: "msauth.net.aabg.CloudDrive://auth")!

    static var isAvailable: Bool {
        #if canImport(MSAL)
        true
        #else
        false
        #endif
    }

    #if canImport(MSAL)
    private static var activeAttempt: UUID?

    static func authorize(clientID: String,
                          presentationViewController: NSViewController? = nil) async throws -> CloudOAuthTokens {
        try Task.checkCancellation()
        let clean = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: clean) != nil, Bundle.main.bundleIdentifier == bundleID else {
            throw StorageError.notConfigured
        }
        guard activeAttempt == nil else { throw OneDriveMSALAuthorizationError.authorizationInProgress }
        guard let controller = presentationViewController ?? NSApp.keyWindow?.contentViewController
                ?? NSApp.mainWindow?.contentViewController,
              controller.view.window != nil else {
            throw OneDriveMSALAuthorizationError.presentationUnavailable
        }
        let attempt = UUID()
        activeAttempt = attempt
        defer { if activeAttempt == attempt { activeAttempt = nil } }

        let client: MSALPublicClientApplication
        do {
            let authority = try MSALAADAuthority(url: URL(string: "https://login.microsoftonline.com/common")!)
            let config = MSALPublicClientApplicationConfig(clientId: clean,
                redirectUri: redirectURI.absoluteString, authority: authority)
            // Do not use MSAL's shared Microsoft token group. The SDK's
            // documented bundle-ID setting selects the private app group.
            config.cacheConfig.keychainSharingGroup = bundleID
            config.extendedLifetimeEnabled = false
            client = try MSALPublicClientApplication(configuration: config)
        } catch {
            throw StorageError.notConfigured
        }
        // A current or previous authorized account must not be removed by a
        // qualification attempt. Stop instead of altering its cache.
        do {
            guard try client.allAccounts().isEmpty else {
                throw OneDriveMSALAuthorizationError.existingAccountCache
            }
        } catch let error as OneDriveMSALAuthorizationError {
            throw error
        } catch {
            throw StorageError.authenticationFailed
        }

        let web = MSALWebviewParameters(authPresentationViewController: controller)
        web.webviewType = .authenticationSession
        web.prefersEphemeralWebBrowserSession = true
        // Only read permission is requested: this flow is not authorization for
        // production writes to a mounted encrypted namespace.
        let parameters = MSALInteractiveTokenParameters(
            scopes: ["https://graph.microsoft.com/Files.Read"], webviewParameters: web)
        parameters.promptType = .selectAccount

        let result: MSALResult
        do {
            result = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    client.acquireToken(with: parameters) { value, error in
                        if let value {
                            continuation.resume(returning: value)
                        } else if let error = error as NSError?,
                                  error.domain == MSALErrorDomain,
                                  error.code == MSALError.userCanceled.rawValue {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            // No SDK detail, URL, account or token leaves this adapter.
                            continuation.resume(throwing: StorageError.authenticationFailed)
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    // cancelCurrentWebAuthSession is global, so never dismiss
                    // a newly started authorization when a stale task cancels.
                    guard activeAttempt == attempt else { return }
                    _ = MSALPublicClientApplication.cancelCurrentWebAuthSession()
                }
            }
        } catch {
            // A failed sign-in should not leave account credentials behind.
            // Without a result there is no proven account identity to remove.
            do {
                guard try client.allAccounts().isEmpty else {
                    throw OneDriveMSALAuthorizationError.cacheCleanupFailed
                }
            } catch {
                throw OneDriveMSALAuthorizationError.cacheCleanupFailed
            }
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw StorageError.authenticationFailed
        }

        // Execute cleanup even when Swift task cancellation raced successful
        // login. Only the account returned by our own attempt can be removed;
        // never perform a global cache wipe or a browser/device signout.
        do {
            try client.remove(result.account)
            guard try client.allAccounts().isEmpty else {
                throw OneDriveMSALAuthorizationError.cacheCleanupFailed
            }
        } catch {
            throw OneDriveMSALAuthorizationError.cacheCleanupFailed
        }
        try Task.checkCancellation()
        guard !result.accessToken.isEmpty,
              result.authenticationScheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "bearer",
              let expires = result.expiresOn, expires.timeIntervalSinceNow > 60 else {
            throw StorageError.authenticationFailed
        }
        return CloudOAuthTokens(accessToken: result.accessToken, refreshToken: nil, expiresAt: expires)
    }
    #else
    static func authorize(clientID: String,
                          presentationViewController: NSViewController? = nil) async throws -> CloudOAuthTokens {
        // Never substitute a different authorization implementation while
        // claiming that the official SDK is in use.
        throw OneDriveMSALAuthorizationError.missingSDK
    }
    #endif
}
