import Foundation

extension UsageAPI {
    // An optional PAT-authenticated BeeBridge route. Its explicit dates are the
    // only authority for historical empty days. Uncovered dates are omitted.
    func aggregateSnapshot(_ http: UsageHTTPBudget, window: UsageWindow, period: UsagePeriod,
                           accountID: Int64) async throws -> UsageSnapshot? {
        let response = try await http.get("/desktop/v1/usage", query: window.query(),
                                          limit: 1_048_576, allowMissing: true)
        guard let response, !Self.isNewAPIShell(response) else { return nil }
        guard let result = try usageDecode(AggregateResponse.self, response: response) else { throw DesktopUsageError.invalidResponse }
        guard result.accountID == accountID else { throw DesktopUsageError.accountMismatch }
        guard result.timeZone == UsagePeriod.timeZone, result.start == window.start, result.end == window.end else {
            throw DesktopUsageError.invalidResponse
        }
        let requested = Set(window.days.map(\.id))
        var snapshot = UsageSnapshot(accountID: accountID, updatedAt: Date(timeIntervalSince1970: Double(result.end)),
                                     latestDay: period.today.id, hasExplicitCoverage: true,
                                     supportsExactWindow: result.supportsExactWindow == true, queriedDays: window.days.count,
                                     dailySpan: window.days.count, authoritativeDaySpan: window.days.count)
        for row in result.days {
            guard requested.contains(row.date), snapshot.daily[row.date] == nil, row.metrics.isValid else {
                throw DesktopUsageError.invalidResponse
            }
            snapshot.daily[row.date] = row.metrics
        }
        var seen: Set<Int> = []
        for summary in result.summaries {
            guard [7, 30].contains(summary.days), window.days.count >= summary.days, seen.insert(summary.days).inserted else {
                throw DesktopUsageError.invalidResponse
            }
            let rows = window.days.suffix(summary.days).compactMap { snapshot.daily[$0.id] }
            guard summary.coverage.matches(measuredDays: rows.count, windowDays: summary.days) else {
                throw DesktopUsageError.invalidResponse
            }
            var totals = UsageTotals()
            for row in rows { try totals.add(row) }
            var models: [String: UsageTotals] = [:]
            var modelTotals = UsageTotals()
            for model in summary.models {
                guard models[model.name] == nil, model.metrics.isValid, model.metrics.calls > 0 else {
                    throw DesktopUsageError.invalidResponse
                }
                models[model.name] = model.metrics
                try modelTotals.add(model.metrics)
            }
            guard totals == modelTotals else { throw DesktopUsageError.invalidResponse }
            var cache: UsageCacheCounts?
            if let read = summary.cacheRead, let input = summary.cacheInput {
                let counts = UsageCacheCounts(read: try count(read), input: try count(input))
                guard counts.isValid, totals.calls > 0 || counts.input == 0 else {
                    throw DesktopUsageError.invalidResponse
                }
                cache = counts
            } else if summary.cacheRead != nil || summary.cacheInput != nil {
                throw DesktopUsageError.invalidResponse
            }
            snapshot.summaries[summary.days] = UsageSummary(totals: totals, models: models, cacheCounts: cache,
                                                           summaryIsPartial: summary.coverage == .observedPartial)
        }
        return snapshot
    }

    func exactSnapshot(_ http: UsageHTTPBudget, window: UsageWindow, period: UsagePeriod,
                       accountID: Int64) async throws -> UsageSnapshot? {
        let response: UsageHTTPResponse?
        do {
            response = try await http.get("/desktop/v1/usage", query: window.query() + [URLQueryItem(name: "view", value: "interval")],
                                          limit: 524_288, allowMissing: true)
        } catch let error as DesktopUsageError where [.overBudget, .aggregateLimit, .unsupportedWindow].contains(error) {
            return nil
        }
        guard let response, !Self.isNewAPIShell(response) else { return nil }
        guard let result = try usageDecode(AggregateResponse.self, response: response) else { throw DesktopUsageError.invalidResponse }
        guard result.accountID == accountID else { throw DesktopUsageError.accountMismatch }
        guard result.timeZone == UsagePeriod.timeZone, result.start == window.start, result.end == window.end,
              result.summaries.isEmpty, let exact = try usageDecode(ExactPayload.self, response: response) else {
            throw DesktopUsageError.invalidResponse
        }
        var snapshot = UsageSnapshot(accountID: accountID, updatedAt: period.date, latestDay: period.today.id,
                                     hasExplicitCoverage: true, supportsExactWindow: true,
                                     shortDetails: UsageShortDetails(), shortStart: window.start, shortEnd: window.end)
        guard let interval = exact.interval else {
            guard result.days.isEmpty else { throw DesktopUsageError.invalidResponse }
            return snapshot
        }
        let wantedDays = Set(window.days.map(\.id))
        let wantedHours = window.hourIntervals(from: window.start, until: window.end + 1)
        let buckets = Dictionary(uniqueKeysWithValues: wantedHours.map {
            (UsageWindow.hourStart(at: $0.lowerBound), $0.lowerBound)
        })
        guard interval.metrics.isValid, interval.metrics.calls > 0, (1...256).contains(interval.models.count),
              interval.hours.count <= wantedHours.count else { throw DesktopUsageError.invalidResponse }
        for day in result.days {
            guard wantedDays.contains(day.date), snapshot.daily[day.date] == nil, day.metrics.isValid, day.metrics.calls > 0 else {
                throw DesktopUsageError.invalidResponse
            }
            snapshot.daily[day.date] = day.metrics
        }
        guard interval.coverage.matches(measuredDays: snapshot.daily.count, windowDays: wantedDays.count) else {
            throw DesktopUsageError.invalidResponse
        }
        let scope: UsageMeasurementScope = interval.coverage == .complete ? .window : .observed
        var details = UsageShortDetails(quota: UsageMeasurement(interval.metrics.quota, scope),
                                        calls: UsageMeasurement(interval.metrics.calls, scope),
                                        tokens: UsageMeasurement(interval.metrics.tokens, scope), modelScope: scope)
        for model in interval.models {
            guard model.name.utf8.count <= 255, details.models[model.name] == nil, model.metrics.isValid, model.metrics.calls > 0 else {
                throw DesktopUsageError.invalidResponse
            }
            details.models[model.name] = model.metrics
        }
        var hoursByDay: [String: UsageTotals] = [:]
        for hour in interval.hours {
            guard let lower = buckets[hour.start], let day = window.day(at: lower), details.hours[hour.start] == nil,
                  hour.metrics.isValid, hour.metrics.calls > 0 else { throw DesktopUsageError.invalidResponse }
            details.hours[hour.start] = UsageShortDetails.Hour(totals: hour.metrics, scope: scope)
            try hoursByDay[day, default: UsageTotals()].add(hour.metrics)
        }
        guard hoursByDay == snapshot.daily, try UsageTotals.sum(snapshot.daily.values) == interval.metrics,
              try UsageTotals.sum(details.models.values) == interval.metrics else { throw DesktopUsageError.invalidResponse }
        if let rawRead = interval.cacheRead, let rawInput = interval.cacheInput,
           let read = try? count(rawRead), let input = try? count(rawInput) {
            let pair = UsageCacheCounts(read: read, input: input)
            if pair.isValid { details.cacheCounts = pair }
        }
        for (hour, lower) in buckets where details.hours[hour] == nil {
            if let day = window.day(at: lower), snapshot.daily[day] != nil {
                details.hours[hour] = UsageShortDetails.Hour(totals: UsageTotals(), scope: scope)
            }
        }
        snapshot.shortDetails = details
        return snapshot
    }

    // new-api serves its embedded dashboard for an unmounted /desktop path.
    // Match its empty app body and entry script without pinning a build hash.
    private static func isNewAPIShell(_ response: UsageHTTPResponse) -> Bool {
        guard response.status == 200, response.mediaType == "text/html", response.data.count <= 8_192,
              let html = String(data: response.data, encoding: .utf8),
              html.contains("<title>New API</title>"), html.contains("newapi:theme:v1:mode"),
              html.range(of: #"<script defer src="/static/js/index\.[0-9a-f]{10}\.js"></script>"#,
                         options: .regularExpression) != nil else { return false }
        let shell = #"(?s)\A<!doctype html>\s*<html lang="en">\s*<head>.*?</head>\s*<body>\s*<div id="root" translate="no" class="notranslate"></div>\s*</body>\s*</html>\s*\z"#
        return html.range(of: shell, options: .regularExpression) != nil
    }

    private func count(_ raw: String) throws -> Decimal {
        guard (1...36).contains(raw.utf8.count), raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let count = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else {
            throw DesktopUsageError.invalidResponse
        }
        return count
    }
}

private struct AggregateResponse: Decodable {
    let accountID: Int64
    let timeZone: String
    let start: Int64
    let end: Int64
    let days: [Day]
    let summaries: [Summary]
    let supportsExactWindow: Bool?

    enum CodingKeys: String, CodingKey {
        case days, summaries
        case supportsExactWindow = "supports_exact_window"
        case accountID = "account_id", timeZone = "timezone", start = "start_timestamp", end = "end_timestamp"
    }

    struct Day: Decodable {
        let date: String
        let metrics: UsageTotals
    }

    struct Summary: Decodable {
        let days: Int
        let coverage: UsageSummaryCoverage
        let models: [Model]
        let cacheRead: String?
        let cacheInput: String?

        enum CodingKeys: String, CodingKey {
            case days, models, coverage
            case cacheRead = "cache_read_tokens", cacheInput = "cache_input_tokens"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            days = try values.decode(Int.self, forKey: .days)
            // Legacy responses only emitted summaries with every date present.
            coverage = values.contains(.coverage) ? try values.decode(UsageSummaryCoverage.self, forKey: .coverage) : .complete
            models = try values.decode([Model].self, forKey: .models)
            cacheRead = try values.decodeIfPresent(String.self, forKey: .cacheRead)
            cacheInput = try values.decodeIfPresent(String.self, forKey: .cacheInput)
        }
    }

    struct Model: Decodable {
        let name: String
        let metrics: UsageTotals
    }
}

private struct ExactPayload: Decodable {
    let interval: Interval?

    private enum CodingKeys: String, CodingKey { case interval }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.interval) else { throw DesktopUsageError.invalidResponse }
        interval = try values.decodeIfPresent(Interval.self, forKey: .interval)
    }

    struct Interval: Decodable {
        let coverage: UsageSummaryCoverage
        let metrics: UsageTotals
        let models: [AggregateResponse.Model]
        let cacheRead: String?
        let cacheInput: String?
        let hours: [Hour]

        enum CodingKeys: String, CodingKey {
            case coverage, metrics, models, hours
            case cacheRead = "cache_read_tokens", cacheInput = "cache_input_tokens"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            coverage = try values.decode(UsageSummaryCoverage.self, forKey: .coverage)
            metrics = try values.decode(UsageTotals.self, forKey: .metrics)
            models = try values.decode([AggregateResponse.Model].self, forKey: .models)
            hours = try values.decode([Hour].self, forKey: .hours)
            cacheRead = try? values.decode(String.self, forKey: .cacheRead)
            cacheInput = try? values.decode(String.self, forKey: .cacheInput)
        }
    }

    struct Hour: Decodable {
        let start: Int64
        let metrics: UsageTotals

        enum CodingKeys: String, CodingKey {
            case start = "start_timestamp", metrics
        }
    }
}
