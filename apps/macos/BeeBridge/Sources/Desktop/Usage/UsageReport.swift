import Foundation

enum UsageRange: String, CaseIterable, Sendable {
    case last24Hours, today, yesterday, last7Days, last30Days

    var summaryDays: Int? {
        switch self {
        case .last7Days: return 7
        case .last30Days: return 30
        case .last24Hours, .today, .yesterday: return nil
        }
    }
}

enum UsageCalendarSpan: String, CaseIterable, Sendable {
    case month, year
}

struct UsageReport: Sendable {
    let calls: Int64?
    let tokens: Int64?
    var cost: Decimal?
    let cacheRate: Decimal?
    let daily: [UsageDay]
    let calendar: [UsageDay]
    let models: [ModelUsage]
    let updatedAt: Date
    let isStale: Bool
    var summaryIsPartial: Bool = false
    // The bounds represent the selected window at read time.
    var intervalStart: Date? = nil
    var intervalEnd: Date? = nil
    var hourly: [UsageHour] = []
    var costScope: UsageMeasurementScope? = nil
    var callsScope: UsageMeasurementScope? = nil
    var tokensScope: UsageMeasurementScope? = nil
    var modelScope: UsageMeasurementScope? = nil
    var cacheIsSampled = false
}

struct UsageHour: Identifiable, Sendable {
    let start: Int64
    let end: Int64 // Exclusive Unix second.
    var id: Int64 { start }
    let cost: Decimal?
    var calls: Int64? = nil
    var tokens: Int64? = nil
    var scope: UsageMeasurementScope? = nil
}

struct UsageDay: Identifiable, Sendable {
    let id: String
    let calls: Int64?
    let tokens: Int64?
    let cost: Decimal?
}

struct ModelUsage: Identifiable, Sendable {
    let id: String
    let calls: Int64?
    let tokens: Int64?
    let cost: Decimal?
}

func formatTokens(_ count: Int64?) -> String {
    guard let count, count >= 0 else { return "—" }
    guard count >= 1_000 else { return String(count) }
    let suffixes = ["K", "M", "B", "T", "P", "E"]
    var index = 0
    var scale: Int64 = 1_000
    while index < suffixes.count - 1, count / scale >= 1_000 {
        scale *= 1_000
        index += 1
    }
    func hundredths(at scale: Int64) -> Int64 {
        let step = scale / 100
        return count / scale * 100 + (count % scale + step / 2) / step
    }
    var rounded = hundredths(at: scale)
    if rounded >= 100_000, index < suffixes.count - 1 {
        index += 1
        rounded = hundredths(at: scale * 1_000)
    }
    let fraction = rounded % 100
    return "\(rounded / 100).\(fraction < 10 ? "0" : "")\(fraction)\(suffixes[index])"
}

func formatUSD(_ amount: Decimal?) -> String {
    guard let amount, !amount.isNaN else { return "—" }
    return amount.formatted(.currency(code: "USD")
        .locale(Locale(identifier: "en_US"))
        .precision(.fractionLength(2))
        .rounded(rule: .toNearestOrAwayFromZero))
}

struct UsageTotals: Codable, Equatable, Sendable {
    var calls: Int64 = 0
    var tokens: Int64 = 0
    var quota: Int64 = 0

    var isValid: Bool { calls >= 0 && tokens >= 0 && quota >= 0 && (calls > 0 || (tokens == 0 && quota == 0)) }

    func covers(_ other: Self) -> Bool { calls >= other.calls && tokens >= other.tokens && quota >= other.quota }

    mutating func add(_ other: Self) throws {
        calls = try usageSum(calls, other.calls)
        tokens = try usageSum(tokens, other.tokens)
        quota = try usageSum(quota, other.quota)
    }

    static func sum(_ values: some Sequence<Self>) throws -> Self {
        var totals = Self()
        for value in values { try totals.add(value) }
        return totals
    }

    func subtracting(_ other: Self) -> Self? {
        guard covers(other) else { return nil }
        let difference = Self(calls: calls - other.calls, tokens: tokens - other.tokens, quota: quota - other.quota)
        return difference.isValid ? difference : nil
    }

    func cost(at ratio: Decimal?) -> Decimal? {
        guard let ratio, !ratio.isNaN, ratio > 0 else { return nil }
        let dollars = Decimal(quota) / ratio
        return dollars.isNaN ? nil : dollars
    }
}

func usageSum(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow else { throw DesktopUsageError.invalidResponse }
    return sum
}

struct UsageCacheCounts: Codable, Sendable {
    var read: Decimal = 0
    var input: Decimal = 0

    var isValid: Bool { !read.isNaN && !input.isNaN && read >= 0 && input >= read }
    var rate: Decimal? {
        guard isValid, input > 0 else { return nil }
        return read * 100 / input
    }

    mutating func add(_ other: Self) {
        read += other.read
        input += other.input
    }
}

enum UsageSummaryCoverage: String, Decodable {
    case complete
    case observedPartial = "observed_partial"

    func matches(measuredDays: Int, windowDays: Int) -> Bool {
        switch self {
        case .complete: return measuredDays == windowDays
        case .observedPartial: return measuredDays > 0 && measuredDays < windowDays
        }
    }
}

struct UsageSummary: Codable, Sendable {
    let totals: UsageTotals
    let models: [String: UsageTotals]
    let cacheCounts: UsageCacheCounts?
    var summaryIsPartial: Bool = false
}

extension UsageSummary {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        totals = try values.decode(UsageTotals.self, forKey: .totals)
        models = try values.decode([String: UsageTotals].self, forKey: .models)
        cacheCounts = try values.decodeIfPresent(UsageCacheCounts.self, forKey: .cacheCounts)
        if values.contains(.summaryIsPartial) { summaryIsPartial = try values.decode(Bool.self, forKey: .summaryIsPartial) }
    }
}

enum UsageMeasurementScope: String, Codable, Sendable {
    case window, consumptionLogs, observed, completeHours

    var isSubtotal: Bool { self == .observed || self == .completeHours }
}

struct UsageMeasurement: Codable, Sendable {
    let value: Int64
    let scope: UsageMeasurementScope

    init(_ value: Int64, _ scope: UsageMeasurementScope) {
        self.value = value
        self.scope = scope
    }
}

struct UsageShortDetails: Codable, Sendable {
    struct Hour: Codable, Sendable {
        let totals: UsageTotals
        let scope: UsageMeasurementScope
    }

    var quota: UsageMeasurement?
    var calls: UsageMeasurement?
    var tokens: UsageMeasurement?
    var cacheCounts: UsageCacheCounts?
    var cacheIsSampled: Bool?
    var models: [String: UsageTotals] = [:]
    var modelScope: UsageMeasurementScope?
    // Keyed by Unix hour start, including the two potentially clipped hours.
    var hours: [Int64: Hour] = [:]

    var hasCoverage: Bool {
        quota != nil || calls != nil || tokens != nil || cacheCounts?.rate != nil || !models.isEmpty || !hours.isEmpty
    }

    var isPartial: Bool {
        [quota, calls, tokens].contains { $0?.scope.isSubtotal == true } || modelScope?.isSubtotal == true
    }
}

struct UsageSnapshot: Codable, Sendable {
    let accountID: Int64
    let updatedAt: Date
    let latestDay: String
    var hasExplicitCoverage = false
    var supportsExactWindow = false
    // Old snapshots without this field requested at least 30 days.
    var queriedDays: Int?
    var daily: [String: UsageTotals] = [:]
    var summaries: [Int: UsageSummary] = [:]
    var weeklyLogQuota: Int64?
    // Hourly dashboard records can support a model breakdown while window totals
    // and paired cache measurements are unknown.
    var observedModels: [Int: [String: UsageTotals]]?
    var credentialDigest: String?
    var dailySpan: Int?
    var authoritativeDaySpan: Int?
    // A cached cell for today can predate a refresh of completed dates.
    var calendarTodayMeasuredAt: Date?
    var shortDetails: UsageShortDetails?
    // Kept for reading Usage-v1 files written before the per-metric scopes.
    var shortSummary: UsageSummary?
    var shortModels: [String: UsageTotals]?
    // Rolling and day slices have their own dates and must never feed the heatmap.
    var shortStart: Int64?
    var shortEnd: Int64?
    var shortHourlyQuota: [Int64: Int64]?
    var calendarHistoryAttempted: Bool?
    var calendarYesterdayObservedOnly: Bool?
    var calendarCachedYesterdayAt: Date?
    // Separates older observations from the model totals assembled on each tick.
    var monthHistory: UsageMonthHistory?

    enum CodingKeys: String, CodingKey {
        case accountID, updatedAt, latestDay, hasExplicitCoverage, supportsExactWindow, queriedDays, daily, summaries, observedModels, weeklyLogQuota
        case credentialDigest, dailySpan, authoritativeDaySpan, calendarTodayMeasuredAt, shortSummary, shortModels, shortStart, shortEnd
        case shortDetails, shortHourlyQuota, calendarHistoryAttempted, calendarYesterdayObservedOnly, calendarCachedYesterdayAt, monthHistory
    }

    var hasCoverage: Bool {
        !daily.isEmpty || !summaries.isEmpty || weeklyLogQuota != nil || shortDetails?.hasCoverage == true || shortSummary != nil ||
            shortHourlyQuota?.isEmpty == false || shortModels?.isEmpty == false
    }

    func summary(for period: UsagePeriod, days: Int) -> UsageSummary? {
        guard latestDay == period.today.id, let summary = summaries[days] else { return nil }
        let coverage: UsageSummaryCoverage = summary.summaryIsPartial ? .observedPartial : .complete
        let measured = period.calendar.suffix(days).filter { daily[$0.id] != nil }.count
        return coverage.matches(measuredDays: measured, windowDays: days) ? summary : nil
    }

    func recordedWeeklyQuota(for period: UsagePeriod) -> Int64? {
        let records = period.window(for: .last7Days).days.compactMap { daily[$0.id] }.filter(\.isValid)
        return try? records.map(\.quota).reduce(0, usageSum)
    }

    func completeWeeklyQuota(for period: UsagePeriod) -> Int64? {
        guard latestDay == period.today.id, updatedAt.timeIntervalSince1970 < Double(period.end) + 1 else { return nil }
        if let summary = summary(for: period, days: 7), !summary.summaryIsPartial { return summary.totals.quota }
        guard let weeklyLogQuota, let observed = recordedWeeklyQuota(for: period), weeklyLogQuota >= observed else { return nil }
        return weeklyLogQuota
    }

    func overviewReport(for period: UsagePeriod, ratio: Decimal?, stale: Bool) -> UsageReport {
        var report = report(for: period, days: 7, ratio: ratio, calendar: false, stale: stale)
        if let quota = completeWeeklyQuota(for: period) {
            report.cost = UsageTotals(quota: quota).cost(at: ratio)
            if summary(for: period, days: 7)?.summaryIsPartial != false { report.costScope = .consumptionLogs }
        } else {
            report.cost = recordedWeeklyQuota(for: period).flatMap { $0 > 0 ? UsageTotals(quota: $0).cost(at: ratio) : nil }
            report.costScope = report.cost == nil ? nil : .observed
        }
        return report
    }

    func report(for period: UsagePeriod, days: Int, ratio: Decimal?, calendar: Bool, stale: Bool) -> UsageReport {
        let range: UsageRange = days == 7 ? .last7Days : .last30Days
        return report(for: period, range: range, ratio: ratio,
                      calendarDays: calendar ? period.calendar[...] : [], calendarTotals: daily, stale: stale)
    }

    func report(for period: UsagePeriod, range: UsageRange, ratio: Decimal?, calendarDays: ArraySlice<UsagePeriod.Day>,
                calendarTotals: [String: UsageTotals], stale: Bool, cachedYesterdayAt: Date? = nil) -> UsageReport {
        // Usage-v1 snapshots always recorded their observation time, even
        // when the short range's explicit bounds were absent.
        let window = if range.summaryDays == nil, (shortStart == nil || shortEnd == nil), updatedAt < period.date {
            UsagePeriod(now: updatedAt, calendarSpan: .month).window(for: range)
        } else {
            period.window(for: range)
        }
        let summary: UsageSummary?
        let observations: [String: UsageTotals]
        let short: UsageShortDetails?
        if let days = range.summaryDays {
            summary = self.summary(for: period, days: days)
            observations = latestDay == period.today.id ? observedModels?[days] ?? [:] : [:]
            short = nil
        } else {
            summary = nil
            short = shortDetails ?? legacyShortDetails()
            observations = short?.models ?? [:]
        }
        let measuredModels = summary?.models ?? [:]
        let models = (measuredModels.isEmpty ? observations : measuredModels).sorted {
            if $0.value.tokens != $1.value.tokens { return $0.value.tokens > $1.value.tokens }
            return $0.key < $1.key
        }.map { name, totals in
            ModelUsage(id: name, calls: totals.calls, tokens: totals.tokens, cost: totals.cost(at: ratio))
        }
        func project(_ day: UsagePeriod.Day, _ totals: UsageTotals?) -> UsageDay {
            UsageDay(id: day.id, calls: totals?.calls, tokens: totals?.tokens, cost: totals?.cost(at: ratio))
        }
        let intervalStart = shortStart ?? window.start
        let intervalEnd = if let shortEnd {
            Date(timeIntervalSince1970: Double(shortEnd) + 1)
        } else if range.summaryDays == nil {
            Date(timeIntervalSince1970: Double(window.end + 1))
        } else if latestDay == period.today.id {
            min(updatedAt, period.date)
        } else {
            period.date
        }
        let selectedDays: ArraySlice<UsagePeriod.Day> = if let shortEnd {
            ArraySlice(period.calendar.suffix(2).filter { $0.start <= shortEnd && $0.start + 86_400 > intervalStart })
        } else {
            window.days
        }
        let hourly: [UsageHour] = if range.summaryDays == nil {
            window.hourIntervals(from: intervalStart, until: Int64(intervalEnd.timeIntervalSince1970)).map { hour in
                let measurement = short?.hours[UsageWindow.hourStart(at: hour.lowerBound)]
                let cost = measurement?.totals.cost(at: ratio) ?? shortHourlyQuota?[hour.lowerBound].flatMap {
                    UsageTotals(quota: $0).cost(at: ratio)
                }
                return UsageHour(start: hour.lowerBound, end: hour.upperBound, cost: cost,
                                 calls: measurement?.totals.calls, tokens: measurement?.totals.tokens,
                                 scope: measurement?.scope ?? (cost == nil ? nil : .observed))
            }
        } else {
            []
        }
        return UsageReport(
            calls: short?.calls?.value ?? summary?.totals.calls, tokens: short?.tokens?.value ?? summary?.totals.tokens,
            cost: short?.quota.flatMap { UsageTotals(quota: $0.value).cost(at: ratio) } ?? summary?.totals.cost(at: ratio),
            cacheRate: short?.cacheCounts?.rate ?? summary?.cacheCounts?.rate,
            daily: selectedDays.map { project($0, daily[$0.id]) },
            calendar: calendarDays.map { project($0, calendarTotals[$0.id]) }, models: models,
            updatedAt: cachedYesterdayAt.map { min($0, updatedAt) } ?? updatedAt, isStale: stale,
            summaryIsPartial: short?.isPartial ?? summary?.summaryIsPartial ?? !observations.isEmpty,
            intervalStart: Date(timeIntervalSince1970: Double(intervalStart)), intervalEnd: intervalEnd, hourly: hourly,
            costScope: short?.quota?.scope, callsScope: short?.calls?.scope, tokensScope: short?.tokens?.scope,
            modelScope: short?.modelScope, cacheIsSampled: short?.cacheIsSampled == true
        )
    }

    private func legacyShortDetails() -> UsageShortDetails {
        let summaryModels = shortSummary?.models ?? [:]
        let models = summaryModels.isEmpty ? shortModels ?? [:] : summaryModels
        let validModels = models.filter { $0.value.isValid && $0.value.calls > 0 }
        let scope: UsageMeasurementScope = shortSummary?.summaryIsPartial == false ? .window : .observed
        let modelScope = summaryModels.isEmpty ? .observed : scope
        var details = UsageShortDetails(models: validModels, modelScope: validModels.isEmpty ? nil : modelScope)
        if let summary = shortSummary, summary.totals.isValid {
            details.calls = UsageMeasurement(summary.totals.calls, scope)
            details.tokens = UsageMeasurement(summary.totals.tokens, scope)
            details.quota = UsageMeasurement(summary.totals.quota, scope)
            details.cacheCounts = summary.cacheCounts
        } else {
            // Daily slices and model rows can overlap. Use one verified subtotal.
            let dates = daily.values.filter { $0.isValid && $0.calls > 0 }
            let metrics = try? UsageTotals.sum(dates.isEmpty ? Array(validModels.values) : dates)
            if let metrics, metrics.calls > 0 {
                details.calls = UsageMeasurement(metrics.calls, .observed)
                details.tokens = UsageMeasurement(metrics.tokens, .observed)
                details.quota = UsageMeasurement(metrics.quota, .observed)
            }
        }
        return details
    }
}

extension UsageSnapshot {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try fields.decode(Int64.self, forKey: .accountID)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
        latestDay = try fields.decode(String.self, forKey: .latestDay)
        hasExplicitCoverage = try fields.decodeIfPresent(Bool.self, forKey: .hasExplicitCoverage) ?? false
        supportsExactWindow = try fields.decodeIfPresent(Bool.self, forKey: .supportsExactWindow) ?? false
        queriedDays = try fields.decodeIfPresent(Int.self, forKey: .queriedDays)
        daily = try fields.decode([String: UsageTotals].self, forKey: .daily)
        summaries = try fields.decode([Int: UsageSummary].self, forKey: .summaries)
        weeklyLogQuota = try fields.decodeIfPresent(Int64.self, forKey: .weeklyLogQuota)
        observedModels = try fields.decodeIfPresent([Int: [String: UsageTotals]].self, forKey: .observedModels)
        credentialDigest = try fields.decodeIfPresent(String.self, forKey: .credentialDigest)
        dailySpan = try fields.decodeIfPresent(Int.self, forKey: .dailySpan)
        authoritativeDaySpan = try fields.decodeIfPresent(Int.self, forKey: .authoritativeDaySpan)
        calendarTodayMeasuredAt = try fields.decodeIfPresent(Date.self, forKey: .calendarTodayMeasuredAt)
        shortDetails = try fields.decodeIfPresent(UsageShortDetails.self, forKey: .shortDetails)
        shortSummary = try fields.decodeIfPresent(UsageSummary.self, forKey: .shortSummary)
        shortModels = try fields.decodeIfPresent([String: UsageTotals].self, forKey: .shortModels)
        shortStart = try fields.decodeIfPresent(Int64.self, forKey: .shortStart)
        shortEnd = try fields.decodeIfPresent(Int64.self, forKey: .shortEnd)
        shortHourlyQuota = try fields.decodeIfPresent([Int64: Int64].self, forKey: .shortHourlyQuota)
        calendarHistoryAttempted = try fields.decodeIfPresent(Bool.self, forKey: .calendarHistoryAttempted)
        calendarYesterdayObservedOnly = try fields.decodeIfPresent(Bool.self, forKey: .calendarYesterdayObservedOnly)
        calendarCachedYesterdayAt = try fields.decodeIfPresent(Date.self, forKey: .calendarCachedYesterdayAt)
        monthHistory = try fields.decodeIfPresent(UsageMonthHistory.self, forKey: .monthHistory)
    }
}

// Stores the portion of the 30-day summary preceding the trailing seven dates.
// A subsequent seven-day aggregate can replace its own slice without carrying
// old recent totals into the new report.
struct UsageMonthHistory: Codable, Sendable {
    let daily: [String: UsageTotals]
    let summary: UsageSummary?
    let observedModels: [String: UsageTotals]?

    init(snapshot: UsageSnapshot, period: UsagePeriod) {
        let dates = period.window(for: .last30Days).days.dropLast(7)
        daily = Dictionary(uniqueKeysWithValues: dates.compactMap { day in snapshot.daily[day.id].map { (day.id, $0) } })
        if daily.count == dates.count, daily.values.allSatisfy({ $0.calls == 0 }) {
            summary = .empty
            observedModels = nil
        } else {
            summary = try? Self.olderSummary(snapshot, period: period, daily: daily)
            if let month = snapshot.observedModels?[30], let week = snapshot.observedModels?[7] {
                observedModels = Self.subtractModels(week, from: month)
            } else {
                observedModels = nil
            }
        }
    }

    private static func olderSummary(_ snapshot: UsageSnapshot, period: UsagePeriod, daily: [String: UsageTotals]) throws -> UsageSummary? {
        guard let month = snapshot.summary(for: period, days: 30) else { return nil }
        let measuredWeek = period.window(for: .last7Days).days.contains { snapshot.daily[$0.id] != nil }
        guard let week = snapshot.summary(for: period, days: 7) ?? (measuredWeek ? nil : .empty),
              let totals = month.totals.subtracting(week.totals), totals == (try UsageTotals.sum(daily.values)),
              let models = subtractModels(week.models, from: month.models), totals == (try UsageTotals.sum(models.values)) else { return nil }
        var cache: UsageCacheCounts?
        if totals.calls > 0, let all = month.cacheCounts, all.input > 0,
           let recent = Self.cacheCounts(for: week) {
            let difference = UsageCacheCounts(read: all.read - recent.read, input: all.input - recent.input)
            if difference.isValid { cache = difference }
        }
        return UsageSummary(totals: totals, models: models, cacheCounts: cache)
    }

    static func update(_ recent: UsageSnapshot, using history: Self?, for period: UsagePeriod) -> UsageSnapshot {
        let olderDays = history?.daily ?? [:]
        var snapshot = recent
        snapshot.queriedDays = 30
        snapshot.monthHistory = history
        snapshot.daily.merge(olderDays) { newer, _ in newer }
        let recentSummary = recent.summary(for: period, days: 7)
        let recentModels = recentSummary?.models ?? recent.observedModels?[7] ?? [:]
        let historicalModels = history?.summary?.models ?? history?.observedModels ?? [:]
        snapshot.observedModels = [7: recentModels]
        snapshot.observedModels?[30] = (try? combineModels(historicalModels, with: recentModels)) ?? recentModels
        // Empty observations support a subtotal for measured dates. Missing dates do not establish zero cache usage.
        let unknown = UsageSummary(totals: UsageTotals(), models: [:], cacheCounts: nil, summaryIsPartial: true)
        guard let older = history?.summary ?? (olderDays.isEmpty && historicalModels.isEmpty ? unknown : nil),
              let week = recentSummary ?? (recent.daily.isEmpty && recent.hasExplicitCoverage ? unknown : nil),
              !snapshot.daily.isEmpty else {
            snapshot.summaries[30] = nil
            return snapshot
        }
        snapshot.summaries[30] = try? combine(older, with: week, measuredDays: snapshot.daily.count)
        return snapshot
    }

    private static func subtractModels(_ recent: [String: UsageTotals], from month: [String: UsageTotals]) -> [String: UsageTotals]? {
        var models = month
        for (name, totals) in recent {
            guard let remaining = models[name]?.subtracting(totals) else { return nil }
            models[name] = remaining.calls > 0 ? remaining : nil
        }
        return models
    }

    private static func combineModels(_ historical: [String: UsageTotals], with recent: [String: UsageTotals]) throws -> [String: UsageTotals] {
        var models = historical
        for (name, totals) in recent { try models[name, default: UsageTotals()].add(totals) }
        return models
    }

    private static func combine(_ older: UsageSummary, with week: UsageSummary, measuredDays: Int) throws -> UsageSummary {
        var totals = older.totals
        try totals.add(week.totals)
        let models = try combineModels(older.models, with: week.models)
        var cache: UsageCacheCounts?
        if var historical = older.cacheCounts, let recent = cacheCounts(for: week) {
            historical.add(recent)
            if historical.isValid { cache = historical }
        }
        return UsageSummary(totals: totals, models: models, cacheCounts: cache, summaryIsPartial: measuredDays < 30)
    }

    private static func cacheCounts(for summary: UsageSummary) -> UsageCacheCounts? {
        if summary.totals.calls == 0 && !summary.summaryIsPartial { return UsageCacheCounts() }
        return summary.cacheCounts.flatMap { $0.input > 0 ? $0 : nil }
    }

}

private extension UsageSummary {
    static let empty = UsageSummary(totals: UsageTotals(), models: [:], cacheCounts: UsageCacheCounts())
}

struct UsagePeriod: Sendable {
    struct Day: Sendable {
        let id: String
        let start: Int64
    }

    static let timeZone = "Asia/Shanghai"
    let date: Date
    let calendar: [Day]
    let end: Int64
    var today: Day { calendar[calendar.count - 1] }

    init(now: Date, calendarSpan: UsageCalendarSpan = .year) {
        date = now
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = TimeZone(identifier: Self.timeZone)!
        let today = shanghai.startOfDay(for: now)
        let daysSinceMonday = (shanghai.component(.weekday, from: today) + 5) % 7
        let count = calendarSpan == .month ? 30 : 52 * 7 + daysSinceMonday + 1
        let formatter = DateFormatter()
        formatter.calendar = shanghai
        formatter.timeZone = shanghai.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        calendar = (0..<count).reversed().map { offset in
            let date = shanghai.date(byAdding: .day, value: -offset, to: today)!
            return Day(id: formatter.string(from: date), start: Int64(date.timeIntervalSince1970))
        }
        end = Int64(now.timeIntervalSince1970.rounded(.down))
    }

    func days(in span: UsageCalendarSpan) -> ArraySlice<Day> {
        switch span {
        case .month: return calendar.suffix(30)
        case .year: return calendar[...]
        }
    }

    func window(for range: UsageRange) -> UsageWindow {
        let count = calendar.count
        switch range {
        case .last24Hours:
            let start = end - 86_400
            let rollingDays = calendar.suffix(2).filter { $0.start < end }
            return UsageWindow(days: ArraySlice(rollingDays), start: start, end: end - 1)
        case .today: return window((count - 1)..<count)
        case .yesterday: return window((count - 2)..<(count - 1))
        case .last7Days: return window((count - 7)..<count)
        case .last30Days: return window((count - 30)..<count)
        }
    }

    func window(_ indexes: Range<Int>) -> UsageWindow {
        let lastSecond = indexes.upperBound == calendar.count ? end : calendar[indexes.upperBound].start - 1
        return UsageWindow(days: calendar[indexes], end: lastSecond)
    }
}

struct UsageWindow {
    let days: ArraySlice<UsagePeriod.Day>
    let start: Int64
    let end: Int64

    init(days: ArraySlice<UsagePeriod.Day>, start: Int64? = nil, end: Int64) {
        self.days = days
        self.start = start ?? days[days.startIndex].start
        self.end = end
    }

    // Shanghai's wall-clock hour boundaries are whole UTC hours for the API's
    // supported modern dates. The dashboard uses these same Unix hour starts.
    static func hourStart(at timestamp: Int64) -> Int64 { timestamp / 3_600 * 3_600 }

    func hourIntervals(from lowerBound: Int64, until upperBound: Int64) -> [Range<Int64>] {
        guard lowerBound < upperBound, upperBound - lowerBound <= 86_400 else { return [] }
        return stride(from: Self.hourStart(at: lowerBound), to: upperBound, by: 3_600).map { hour in
            max(hour, lowerBound)..<min(hour + 3_600, upperBound)
        }
    }

    var completeHours: UsageWindow? {
        let first = Self.hourStart(at: start + 3_599)
        let last = Self.hourStart(at: end + 1) - 1
        guard first <= last else { return nil }
        return UsageWindow(days: days, start: first, end: last)
    }

    func day(at second: Int64) -> String? {
        guard (start...end).contains(second) else { return nil }
        return days.last(where: { $0.start <= second })?.id
    }

    func query(consume: Bool = false) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "start_timestamp", value: String(start)),
                     URLQueryItem(name: "end_timestamp", value: String(end))]
        if consume { items.append(URLQueryItem(name: "type", value: "2")) }
        return items
    }
}
