import Foundation
import CoreFoundation

struct UsageLogRow: Decodable {
    let id: Int64
    let userID: Int64
    let createdAt: Int64
    let type: Int
    let modelName: String
    let quota: Int64
    let promptTokens: Int64
    let completionTokens: Int64
    let other: String?
    let requestID: String?

    enum CodingKeys: String, CodingKey {
        case id, type, quota, other
        case userID = "user_id", createdAt = "created_at", modelName = "model_name"
        case promptTokens = "prompt_tokens", completionTokens = "completion_tokens"
        case requestID = "request_id"
    }

    var cacheMeasurement: UsageCacheCounts? {
        guard let other, other.utf8.count <= 16_384,
              let metadata = (try? JSONSerialization.jsonObject(with: Data(other.utf8))) as? [String: Any],
              let read = Self.jsonCount(metadata["cache_tokens"]) else { return nil }
        var input = Decimal(promptTokens)
        if metadata["usage_semantic"] as? String == "anthropic" {
            guard let write = Self.jsonCount(metadata["cache_creation_tokens"]) else { return nil }
            input += read + write
        } else if metadata["claude"] as? String == "true" ||
                    (metadata["claude"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue }) == true {
            return nil
        }
        guard input >= read else { return nil }
        return UsageCacheCounts(read: read, input: input)
    }

    private static func jsonCount(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        // Foundation represents fractions/exponents via a floating NSNumber. A
        // Decimal NSNumber also stores integers outside the machine range exactly.
        if !(number is NSDecimalNumber), ["d", "f"].contains(String(cString: number.objCType)) { return nil }
        let digits = number.stringValue.utf8
        guard !digits.isEmpty, digits.count <= 30, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Decimal(string: number.stringValue, locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct UsageLogScan {
    let window: UsageWindow
    let accountID: Int64
    private(set) var totals = UsageTotals()
    private(set) var recentTotals = UsageTotals()
    private(set) var daily: [String: UsageTotals] = [:]
    private(set) var hours: [Int64: UsageTotals] = [:]
    private(set) var models: [String: UsageTotals] = [:]
    private(set) var recentModels: [String: UsageTotals] = [:]
    private var cache = UsageCacheCounts()
    private var recentCache = UsageCacheCounts()
    private var identities: Set<RequestIdentity> = []
    private let recentStart: Int64
    private let countsModels: Bool
    private let countsHours: Bool

    private struct RequestIdentity: Hashable {
        let id: String
        let model: String
        let timestamp: Int64
    }

    init(window: UsageWindow, accountID: Int64, recentStart: Int64, countsModels: Bool, countsHours: Bool = false) {
        self.window = window
        self.accountID = accountID
        self.recentStart = recentStart
        self.countsModels = countsModels
        self.countsHours = countsHours
    }

    func summary(recent: Bool) -> UsageSummary {
        recent ? UsageSummary(totals: recentTotals, models: recentModels, cacheCounts: recentCache)
               : UsageSummary(totals: totals, models: models, cacheCounts: cache)
    }

    mutating func addPaginated(_ row: UsageLogRow) throws {
        // The native list rewrites the public ID to the current offset. Use
        // request identity to detect overlap between independently read pages.
        if let id = row.requestID, !id.isEmpty {
            let identity = RequestIdentity(id: id, model: row.modelName, timestamp: row.createdAt)
            guard identities.insert(identity).inserted else { throw DesktopUsageError.invalidResponse }
        }
        try add(row)
    }

    mutating func add(_ row: UsageLogRow) throws {
        guard row.userID == accountID else { throw DesktopUsageError.accountMismatch }
        guard row.id == (try usageSum(totals.calls, 1)), row.type == 2,
              row.promptTokens >= 0, row.completionTokens >= 0, row.quota >= 0,
              let day = window.day(at: row.createdAt) else { throw DesktopUsageError.invalidResponse }
        let tokens = try usageSum(row.promptTokens, row.completionTokens)
        let metrics = UsageTotals(calls: 1, tokens: tokens, quota: row.quota)
        try totals.add(metrics)
        try daily[day, default: UsageTotals()].add(metrics)
        if countsHours {
            try hours[UsageWindow.hourStart(at: row.createdAt), default: UsageTotals()].add(metrics)
        }
        if countsModels {
            try models[row.modelName, default: UsageTotals()].add(metrics)
            let pair = row.cacheMeasurement
            if let pair { cache.add(pair) }
            if row.createdAt >= recentStart {
                try recentTotals.add(metrics)
                try recentModels[row.modelName, default: UsageTotals()].add(metrics)
                if let pair { recentCache.add(pair) }
            }
        }
    }

    mutating func readExport(_ response: UsageHTTPResponse) throws {
        guard response.mediaType == "application/x-ndjson" else { throw DesktopUsageError.invalidResponse }
        let decoder = JSONDecoder()
        let lines = response.data.split(separator: 10, omittingEmptySubsequences: false)
        var finished = false
        for (index, line) in lines.enumerated() {
            // rc.50 writes a final JSON object, with or without a newline.
            if index == lines.count - 1 && line.isEmpty { continue }
            guard !finished, !line.isEmpty else { throw DesktopUsageError.invalidResponse }
            let data = Data(line)
            if let row = try? decoder.decode(UsageLogRow.self, from: data) {
                try add(row)
            } else {
                guard let footer = try? decoder.decode(UsageEnvelope<ExportFooter>.self, from: data),
                      footer.success, footer.data?.count == totals.calls else { throw DesktopUsageError.invalidResponse }
                finished = true
            }
        }
        guard finished else { throw DesktopUsageError.invalidResponse }
    }

    private struct ExportFooter: Decodable {
        let count: Int64
    }
}

struct UsageLogPage: Decodable {
    let page: Int
    let pageSize: Int
    let total: Int64
    let items: [UsageLogRow]?

    enum CodingKeys: String, CodingKey {
        case page, total, items
        case pageSize = "page_size"
    }
}

struct UsageHourlyRow: Decodable {
    let userID: Int64
    let username: String
    let modelName: String
    let createdAt: Int64
    let calls: Int64
    let tokens: Int64
    let quota: Int64

    var totals: UsageTotals { UsageTotals(calls: calls, tokens: tokens, quota: quota) }

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", modelName = "model_name", createdAt = "created_at"
        case username
        case calls = "count", tokens = "token_used", quota
    }
}

struct UsageHourlyScan {
    struct Bucket: Hashable {
        let username: String
        let model: String
        let hour: Int64
    }

    private(set) var daily: [String: UsageTotals] = [:]
    private(set) var hours: [Int64: UsageTotals] = [:]
    private var modelsByDay: [String: [String: UsageTotals]] = [:]

    init(rows: [UsageHourlyRow], window: UsageWindow, accountID: Int64, countsHours: Bool = false) throws {
        var seen: Set<Bucket> = []
        for row in rows {
            guard row.userID == accountID else { throw DesktopUsageError.accountMismatch }
            guard row.createdAt % 3600 == 0, row.calls > 0, row.totals.isValid,
                  let day = window.day(at: row.createdAt),
                  seen.insert(Bucket(username: row.username, model: row.modelName, hour: row.createdAt)).inserted else {
                throw DesktopUsageError.invalidResponse
            }
            try daily[day, default: UsageTotals()].add(row.totals)
            if countsHours { try hours[row.createdAt, default: UsageTotals()].add(row.totals) }
            try modelsByDay[day, default: [:]][row.modelName, default: UsageTotals()].add(row.totals)
        }
    }

    func models(in days: ArraySlice<UsagePeriod.Day>, including existing: [String: UsageTotals] = [:]) throws -> [String: UsageTotals] {
        var models = existing
        for day in days {
            guard let rows = modelsByDay[day.id] else { continue }
            for (name, totals) in rows { try models[name, default: UsageTotals()].add(totals) }
        }
        return models
    }
}
