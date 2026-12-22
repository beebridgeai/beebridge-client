import AppKit
import Foundation

struct ClaudeDesktopGateway {
    static let baseURL = RoutePolicy.gateway
    static let authScheme = "x-api-key"
    static let instructionsURL = URL(string: "https://claude.com/docs/third-party/claude-desktop/in-app-configuration#setup-a-device-without-mdm")!
    static let importFilename = "BeeBridge-Claude-Desktop.json"

    struct Model: Encodable, Equatable, Sendable {
        let name: String
        let behavesAs: String?

        func isValid(excluding key: String? = nil) -> Bool {
            [name, behavesAs].compactMap { $0 }.allSatisfy { value in
                guard ClaudeDesktopGateway.displayable(value), value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return false
                }
                guard let key else { return true }
                let keyBody = String(key.dropFirst(3))
                return !value.contains(key) && value != keyBody && (keyBody.count < 8 || !value.contains(keyBody))
            }
        }
    }

    // Export the flat JSON that Claude's configuration picker imports. Enter the key in Claude's Connection form.
    static func importProfile(model: Model? = nil, excluding key: String? = nil) throws -> Data {
        guard model?.isValid(excluding: key) != false else { throw ClaudeDesktopGatewayIssue.invalidSelection }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Profile(inferenceModels: model.map { [$0] }))
    }

    static func displayable(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.rangeOfCharacter(from: .controlCharacters) == nil &&
            value.range(of: #"(?:sk-|nap_)[a-zA-Z0-9]{8,}"#, options: .regularExpression) == nil
    }

    var copyKey: @MainActor (String) -> Bool = { key in
        let clipboard = NSPasteboard.general
        let item = NSPasteboardItem()
        guard item.setString(key, forType: .string) else { return false }
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        clipboard.prepareForNewContents(with: .currentHostOnly)
        guard clipboard.writeObjects([item]) else { return false }
        let changeCount = clipboard.changeCount
        Task { @MainActor in
            try await Task.sleep(for: .seconds(120))
            if clipboard.changeCount == changeCount { clipboard.clearContents() }
        }
        return true
    }

    private struct Profile: Encodable {
        let inferenceProvider = "gateway"
        let inferenceCredentialKind = "static"
        let inferenceGatewayBaseUrl = ClaudeDesktopGateway.baseURL
        let inferenceGatewayAuthScheme = ClaudeDesktopGateway.authScheme
        let inferenceCustomHeaders: [String: String] = [:]
        let inferenceModels: [Model]?
    }
}
