import Foundation

struct AccountConnection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: Int64
    let name: String
    let quota: Int64
    let quotaPerUSD: Decimal?
    let pat: String
    let expiresAt: Date

    var description: String { "AccountConnection(id: \(id), expiresAt: \(expiresAt))" }
    var debugDescription: String { description }
}

struct DesktopKey: Identifiable, Sendable {
    let id: Int64
    let name: String
    let masked: String
    let usable: Bool
}

enum DesktopAccountError: LocalizedError, Equatable {
    case invalidPAT
    case scopeDenied
    case invalidKeySelection
    case modelKeyRejected
    case noResponsesModels
    case noChatModels
    case noMessagesModels
    case modelCompatibilityPending(ClientTool)
    case unavailable
    case requestRejected
    case invalidResponse
    case alreadyConnecting
    case callbackUnavailable
    case browserUnavailable
    case authorizationDenied
    case authorizationTimedOut
    case authorizationRejected
    case workspaceAuthorizationUnavailable
    case exchangeUncertain
    case localStorage

    var requiresReconnect: Bool { self == .invalidPAT }

    var errorDescription: String? {
        switch self {
        case .invalidPAT: "访问令牌已失效，请重新连接蜂桥。"
        case .scopeDenied: "当前授权缺少此操作所需的权限。"
        case .invalidKeySelection: "请选择有效的 API Key。"
        case .modelKeyRejected: "蜂桥拒绝了此 API Key，请核对启用状态、额度和访问限制。"
        case .noResponsesModels: "该 Key 没有支持 Responses 的模型，请选择其他 Key。"
        case .noChatModels: "未找到可确认支持 Chat Completions 的对话模型。请更换 API Key 或查看手动配置步骤。"
        case .noMessagesModels: "该 Key 没有支持 Messages 的模型，请选择其他 Key。"
        case .modelCompatibilityPending(let tool):
            "模型协议待核验。当前目录暂时无法确认所选 Key 的模型是否支持 \(tool == .codex ? "Responses" : "Messages")，请刷新目录或选择其他 Key。"
        case .unavailable: "暂时无法连接蜂桥，请稍后重试。"
        case .requestRejected: "蜂桥拒绝了本次请求。"
        case .invalidResponse: "蜂桥返回了无法确认的响应。"
        case .alreadyConnecting: "蜂桥授权正在进行。"
        case .callbackUnavailable: "无法建立本机授权回调，请重新连接。"
        case .browserUnavailable: "无法打开系统浏览器。"
        case .authorizationDenied: "本次授权已拒绝。"
        case .authorizationTimedOut: "等待蜂桥授权超时，请重新连接。"
        case .workspaceAuthorizationUnavailable: "工作空间授权暂不可用。你可以先使用个人空间，稍后再重新授权。"
        case .authorizationRejected: "蜂桥无法完成本次授权。"
        case .exchangeUncertain: "无法确认授权结果，请在蜂桥「安全与访问」核对访问令牌。"
        case .localStorage: "无法读取或保存本机账户信息。"
        }
    }
}

enum AccountCredentialFormat {
    static func isPAT(_ value: String) -> Bool {
        value.hasPrefix("nap_") && value.utf8.count == 47 && value.utf8.dropFirst(4).allSatisfy(isAlphanumeric)
    }

    static func modelKey(_ value: String) -> String? {
        let body = value.hasPrefix("sk-") ? value.dropFirst(3) : value[...]
        guard (1...256).contains(body.utf8.count), body.utf8.allSatisfy(isAlphanumeric) else { return nil }
        return "sk-\(body)"
    }

    static func isOpaqueOAuthValue(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
