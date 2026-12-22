import Foundation
import PostHog

/// Configures the PostHog SDK once at launch. Call sites reach the client through `PostHogSDK.shared`.
enum Analytics {
    // The project token is a public client-side key, so a value always ships in release builds,
    // where scheme environment variables are not injected. The environment only overrides it.
    private static let defaultProjectToken = "phc_pZnS7xDoVnpMZBGZrodFFk48miT4HcYoXSh7c95s8jDs"
    private static let defaultHost = "https://us.i.posthog.com"

    static func start() {
        let environment = ProcessInfo.processInfo.environment
        let token = value(environment["POSTHOG_PROJECT_TOKEN"]) ?? defaultProjectToken
        let host = value(environment["POSTHOG_HOST"]) ?? defaultHost
        let config = PostHogConfig(projectToken: token, host: host)
        // Report uncaught exceptions and crashes the app does not handle itself.
        config.errorTrackingConfig.autoCapture = true
        // Logs are manual: only lines sent through `Analytics.logInfo` leave the app. `config.logs` must be set before setup.
        config.logs.serviceName = "beebridge-macos"
        #if DEBUG
        config.logs.environment = "development"
        #else
        config.logs.environment = "production"
        #endif
        PostHogSDK.shared.setup(config)
        logInfo("app launched")
    }

    /// Sends one purpose-written line to PostHog Logs (via the SDK logger, which is nil before setup). The app's own logging is not exported.
    /// Attributes must never carry names, keys, tokens, paths or other user data.
    static func logInfo(_ message: String, attributes: [String: Any] = [:]) {
        PostHogSDK.shared.logger?.info(message, attributes: attributes)
    }

    /// Ties everything captured on this Mac to the BeeBridge account. The distinct id is the account's
    /// numeric primary key; the display name is a person property, never an event property.
    static func identify(accountID: Int64, name: String) {
        var properties: [String: Any] = [:]
        if !name.isEmpty { properties["name"] = name }
        PostHogSDK.shared.identify(String(accountID), userProperties: properties)
    }

    /// Records a product action. The SDK attributes it to the identified account; never pass names, keys or tokens.
    static func capture(_ event: String, properties: [String: Any]? = nil) {
        PostHogSDK.shared.capture(event, properties: properties)
    }

    /// Starts a fresh anonymous identity once the account is disconnected.
    static func reset() {
        PostHogSDK.shared.reset()
    }

    private static func value(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
