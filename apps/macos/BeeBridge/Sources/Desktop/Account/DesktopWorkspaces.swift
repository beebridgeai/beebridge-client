import Foundation

enum WorkspaceRange: Int, CaseIterable, Identifiable, Sendable {
    case week = 7, fortnight = 14, month = 30

    var id: Int { rawValue }
    var title: String { "近 \(rawValue) 天" }
}

struct WorkspaceMembership: Decodable, Equatable, Identifiable, Sendable {
    let tenantID: UUID
    let name: String
    let role: String
    let memberID: UUID
    let workUserID: String
    let version: String

    var id: UUID { tenantID }

    enum CodingKeys: String, CodingKey {
        case tenantID = "tenant_id"
        case memberID = "member_id"
        case workUserID = "work_user_id"
        case name, role, version
    }

    var isValid: Bool {
        WorkspaceWire.isLabel(name) && ["admin", "member"].contains(role)
            && WorkspaceWire.positiveID(workUserID) && WorkspaceWire.positiveID(version)
    }

    func matchesMember(_ other: Self) -> Bool {
        tenantID == other.tenantID && memberID == other.memberID && workUserID == other.workUserID
    }

    func identity(accountID: Int64) -> WorkspaceIdentity {
        .init(accountID: String(accountID), tenantID: tenantID, memberID: memberID,
              workUserID: workUserID, version: version)
    }
}

struct WorkspaceIdentity: Codable, Equatable, Hashable, Sendable {
    let accountID: String
    let tenantID: UUID
    let memberID: UUID
    let workUserID: String
    let version: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case tenantID = "tenant_id"
        case memberID = "member_id"
        case workUserID = "work_user_id"
        case version
    }
}

struct WorkspaceDirectory: Decodable, Sendable {
    let accountID: String
    let workKeysEnabled: Bool
    let items: [WorkspaceMembership]

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case workKeysEnabled = "work_keys_enabled"
        case items
    }
}

struct WorkspaceSummary: Decodable, Sendable {
    struct Day: Decodable, Identifiable, Sendable {
        let date: String
        let requests: String
        let spendUSD: WorkspaceAmount?

        var id: String { date }

        enum CodingKeys: String, CodingKey {
            case date, requests
            case spendUSD = "spend_usd"
        }
    }

    struct Model: Decodable, Identifiable, Sendable {
        let name: String
        let spendUSD: WorkspaceAmount?

        var id: String { name }

        enum CodingKeys: String, CodingKey {
            case name
            case spendUSD = "spend_usd"
        }
    }

    let identity: WorkspaceIdentity
    let days: Int
    let balanceUSD: WorkspaceAmount?
    let receivedUSD: WorkspaceAmount?
    let requests: String
    let spendUSD: WorkspaceAmount?
    let series: [Day]
    let models: [Model]

    enum CodingKeys: String, CodingKey {
        case days, requests, series, models
        case balanceUSD = "balance_usd"
        case receivedUSD = "received_usd"
        case spendUSD = "spend_usd"
    }

    init(from decoder: Decoder) throws {
        identity = try WorkspaceIdentity(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        days = try values.decode(Int.self, forKey: .days)
        balanceUSD = try values.decodeIfPresent(WorkspaceAmount.self, forKey: .balanceUSD)
        receivedUSD = try values.decodeIfPresent(WorkspaceAmount.self, forKey: .receivedUSD)
        requests = try values.decode(String.self, forKey: .requests)
        spendUSD = try values.decodeIfPresent(WorkspaceAmount.self, forKey: .spendUSD)
        series = try values.decode([Day].self, forKey: .series)
        models = try values.decode([Model].self, forKey: .models)
    }

    func matches(_ expected: WorkspaceIdentity, range: WorkspaceRange) -> Bool {
        identity == expected && days == range.rawValue && WorkspaceWire.count(requests)
            && series.count <= days && series.allSatisfy { WorkspaceWire.date($0.date) && WorkspaceWire.count($0.requests) }
            && Set(series.map(\.date)).count == series.count && models.allSatisfy { WorkspaceWire.isLabel($0.name) }
            && Set(models.map(\.name)).count == models.count
    }
}

struct WorkspaceAmount: Decodable, Sendable {
    let raw: String
    let decimal: Decimal

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard value.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil,
              value.utf8.count <= 38, let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              !decimal.isNaN else { throw WorkspaceError.invalidResponse }
        raw = value
        self.decimal = decimal
    }
}

struct WorkspaceKey: Decodable, Equatable, Identifiable, Sendable {
    let uuid: UUID
    let name: String
    let group: String
    let maskedKey: String
    let enabled: Bool
    let version: String

    var id: UUID { uuid }
    var label: String { "\(name)  \(maskedKey)" }

    enum CodingKeys: String, CodingKey {
        case uuid, name, group, enabled, version
        case maskedKey = "masked_key"
    }

    var isValid: Bool {
        enabled && WorkspaceWire.isLabel(name) && WorkspaceWire.isLabel(group)
            && WorkspaceWire.isLabel(maskedKey) && maskedKey.contains("****") && WorkspaceWire.keyVersion(version)
    }
}

enum DefaultWorkKeyState: String, Sendable {
    case eligible, available, disabled, expired, exhausted, revoked, pending, unavailable
    case groupUnavailable = "group_unavailable"

    var unavailableMessage: String {
        switch self {
        case .eligible, .unavailable: "默认工作 Key 暂不可用。"
        case .available: "已有默认工作 Key，请重新读取列表。"
        case .disabled: "默认工作 Key 已停用，请联系企业管理员。"
        case .expired: "默认工作 Key 已过期，请联系企业管理员。"
        case .exhausted: "默认工作 Key 的额度已用尽，请联系企业管理员。"
        case .revoked: "默认工作 Key 已撤销，请联系企业管理员。"
        case .groupUnavailable: "默认工作 Key 的 auto 分组不可用，请联系企业管理员。"
        case .pending: "默认工作 Key 正在同步，请稍后重新读取。"
        }
    }
}

struct WorkspaceKeys: Sendable {
    let items: [WorkspaceKey]
    let defaultState: DefaultWorkKeyState?
    let defaultGroup: String?

    var canCreateDefault: Bool { items.isEmpty && defaultState == .eligible && defaultGroup == WorkKeySource.defaultGroup }
}

enum WorkKeySource: Sendable {
    case existing(WorkspaceKey)
    case createDefault

    static let defaultName = "默认工作 Key"
    static let defaultGroup = "auto"
    static let createValue = "create_default"

    var createsDefault: Bool {
        if case .createDefault = self { return true }
        return false
    }
}

struct AuthorizedWorkKey: Sendable {
    let key: WorkspaceKey
    let secret: String
    let receivedAt: Date
}

enum WorkKeyDelivery: String, Codable, Sendable {
    case configure
    case manualDisplay = "manual_display"
}

enum WorkspaceError: LocalizedError, Equatable {
    case consentRequired, unauthorized, membershipLost, keyChanged, requestExpired, unavailable, invalidResponse
    case authorizationDenied, exchangeUncertain, cachePending

    var errorDescription: String? {
        switch self {
        case .consentRequired: "请重新连接蜂桥账户，并在浏览器中允许访问工作空间。"
        case .unauthorized: "工作空间授权已失效，请重新连接蜂桥账户。"
        case .membershipLost: "无法找到此工作空间的有效成员资格。"
        case .keyChanged: "此工作 Key 已变化或不可用，请刷新列表后重新选择。"
        case .requestExpired: "此工作 Key 授权申请已失效，请重新授权。"
        case .unavailable: "暂时无法读取工作空间。请稍后重试。"
        case .invalidResponse: "蜂桥返回了无法核验的工作空间数据。"
        case .authorizationDenied: "本次工作 Key 授权已被拒绝。"
        case .exchangeUncertain: "无法确认本次工作 Key 授权结果。请先重新读取列表。"
        case .cachePending: "工作 Key 正在同步。请稍后重新读取列表。"
        }
    }
}

enum WorkspaceWire {
    static func positiveID(_ value: String) -> Bool {
        guard let id = Int64(value), id > 0 else { return false }
        return String(id) == value
    }

    static func count(_ value: String) -> Bool {
        (1...24).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func date(_ value: String) -> Bool {
        value.utf8.count == 10 && value.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil
    }

    static func isLabel(_ value: String) -> Bool {
        (1...1024).contains(value.utf8.count) && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func keyVersion(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct WorkspaceSnapshot: Sendable {
    let membership: WorkspaceMembership
    let summary: WorkspaceSummary
    let range: WorkspaceRange
    let updatedAt: Date
}

struct DesktopWorkspaceState {
    var directory: WorkspaceDirectory?
    var directoryError: WorkspaceError?
    var active: WorkspaceSnapshot?
    var pending: WorkspaceMembership?
    var failed: WorkspaceMembership?
    var failedRange: WorkspaceRange?
    var message: String?
    var stale = false

    var title: String { active?.membership.name ?? "个人空间" }
    var membership: WorkspaceMembership? { active?.membership }
    var range: WorkspaceRange { active?.range ?? .week }
    var items: [WorkspaceMembership] { directory?.items ?? [] }
    var canConfigureWorkKeys: Bool { directory?.workKeysEnabled == true }
}
