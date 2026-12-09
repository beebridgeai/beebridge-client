import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageCoverageTests: XCTestCase {
    private let period = UsagePeriod(now: UsageFixture.now)
    private let modelMetrics: [String: Int64] = ["calls": 1, "tokens": 9_007_199_254_740_993, "quota": 5]

    private func day(_ offset: Int, _ metrics: [String: Int64]? = nil) -> [String: Any] {
        ["date": period.calendar[period.calendar.count - offset - 1].id, "metrics": metrics ?? modelMetrics]
    }

    private func summary(_ days: Int, _ coverage: String?, _ models: [[String: Any]]) -> [String: Any] {
        var summary: [String: Any] = ["days": days, "models": models, "cache_read_tokens": "0", "cache_input_tokens": "11"]
        summary["coverage"] = coverage
        return summary
    }

    private func decode(_ days: [[String: Any]], _ summaries: [[String: Any]], span: Int = 30) async throws -> UsageSnapshot {
        let window = period.window((period.calendar.count - span)..<period.calendar.count)
        let response = UsageFixture.json(["account_id": 123, "timezone": "Asia/Shanghai", "start_timestamp": window.start,
                                          "end_timestamp": window.end, "days": days, "summaries": summaries])
        let api = UsageAPI(base: URL(string: "https://example.invalid")!, transport: { _, _ in response })
        let http = UsageHTTPBudget(base: api.base, pat: "synthetic-a", transport: api.transport)
        let snapshot = try await api.aggregateSnapshot(http, window: window, period: period, accountID: 123)
        return try XCTUnwrap(snapshot)
    }

    func testSparseMeasuredDaysUseTheirOwnModelAndCacheTotalsAcrossBothWindows() async throws {
        let other: [String: Int64] = ["calls": 2, "tokens": 10, "quota": 7]
        let gpt: [String: Any] = ["name": "gpt", "metrics": modelMetrics]
        let claude: [String: Any] = ["name": "claude", "metrics": other]
        let snapshot = try await decode([day(1), day(9, other)], [summary(7, "observed_partial", [gpt]), summary(30, "observed_partial", [gpt, claude])])
        let cached = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot))
        let week = cached.report(for: period, days: 7, ratio: 10, calendar: true, stale: true)
        XCTAssertTrue(week.summaryIsPartial)
        XCTAssertEqual(week.calls, 1)
        XCTAssertEqual(week.tokens, 9_007_199_254_740_993)
        XCTAssertEqual(week.models.map(\.id), ["gpt"])
        XCTAssertEqual(week.daily.compactMap(\.calls), [1])
        XCTAssertNil(week.daily.last?.tokens)
        XCTAssertEqual(week.cacheRate, 0)
        let month = cached.report(for: period, days: 30, ratio: 10, calendar: false, stale: false)
        XCTAssertTrue(month.summaryIsPartial)
        XCTAssertEqual(month.tokens, 9_007_199_254_741_003)
        XCTAssertEqual(month.cost, Decimal(string: "1.2"))
        XCTAssertEqual(month.models.map(\.id), ["gpt", "claude"])
        XCTAssertEqual(month.daily.compactMap(\.calls), [2, 1])
    }

    func testAllMissingCompleteAndLegacy() async throws {
        let empty = try await decode([], [])
        let unknown = empty.report(for: period, days: 7, ratio: 10, calendar: false, stale: false)
        XCTAssertFalse(unknown.summaryIsPartial)
        XCTAssertNil(unknown.calls)
        XCTAssertTrue(unknown.daily.allSatisfy { $0.calls == nil })
        let small: [String: Int64] = ["calls": 1, "tokens": 20, "quota": 2]
        let measured = (0..<7).map { day($0, small) }
        let models: [[String: Any]] = [["name": "gpt", "metrics": ["calls": 7, "tokens": 140, "quota": 14]]]
        for coverage: String? in ["complete", nil] {
            let snapshot = try await decode(measured, [summary(7, coverage, models)])
            let report = snapshot.report(for: period, days: 7, ratio: nil, calendar: false, stale: false)
            XCTAssertFalse(report.summaryIsPartial)
            XCTAssertEqual(report.calls, 7)
        }
        let old = Data(#"{"totals":{"calls":7,"tokens":140,"quota":14},"models":{"gpt":{"calls":7,"tokens":140,"quota":14}}}"#.utf8)
        let cached = try JSONDecoder().decode(UsageSummary.self, from: old)
        XCTAssertFalse(cached.summaryIsPartial)
        var incompatible = empty
        incompatible.summaries[7] = cached
        XCTAssertNil(incompatible.report(for: period, days: 7, ratio: nil, calendar: false, stale: true).calls)
    }

    func testNativeUpgradeRequiresMeasuredDatesAndExactQuota() async throws {
        let events = (0..<7).map { UsageFixture.Event(day: $0, hour: 1) }
        for statMismatch in [false, true] {
            let fixture = UsageFixture(events: events, endpointAvailable: true, aggregateUncoveredDays: 1)
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
                if statMismatch, request.url?.path == "/api/log/self/stat" { return UsageFixture.json(["quota": 1_300]) }
                return try await fixture.respond(request, limit: limit)
            })
            let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: true)
            XCTAssertEqual(week.summaryIsPartial, statMismatch)
            XCTAssertEqual(week.calls, statMismatch ? 6 : 7)
            XCTAssertEqual(week.daily.last?.calls, statMismatch ? nil : 1)
            if !statMismatch {
                let month = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 1, includeCalendar: true)
                XCTAssertTrue(month.summaryIsPartial)
                XCTAssertEqual(month.calls, 6)
                XCTAssertNil(month.daily.last?.calls)
            }
        }
    }

    func testRejectsImpossibleCoverageAndInvalidCounters() async throws {
        let model: [String: Any] = ["name": "gpt", "metrics": modelMetrics]
        let valid = summary(7, "observed_partial", [model])
        var badCache = valid
        badCache["cache_input_tokens"] = "-1"
        var mismatch = modelMetrics
        mismatch["tokens"]! += 1
        let small: [String: Int64] = ["calls": 1, "tokens": 1, "quota": 1]
        let cases: [([[String: Any]], [[String: Any]], Int)] = [
            ([], [valid], 7), ([day(1)], [summary(7, "complete", [model])], 7),
            ([day(1)], [summary(7, nil, [model])], 7), ([day(1)], [summary(7, "other", [model])], 7),
            ((0..<7).map { day($0, small) }, [summary(7, "observed_partial", [["name": "gpt", "metrics": ["calls": 7, "tokens": 7, "quota": 7]]])], 7),
            ([day(1)], [summary(30, "observed_partial", [model])], 7), ([day(1)], [badCache], 7),
            ([day(1)], [summary(7, "observed_partial", [["name": "gpt", "metrics": mismatch]])], 7),
            ([day(1, ["calls": 1, "tokens": -1, "quota": 5])], [], 7),
            ([day(1, ["calls": 1, "tokens": .max, "quota": 5]), day(2)], [valid], 7)
        ]
        for (index, entry) in cases.enumerated() {
            do {
                _ = try await decode(entry.0, entry.1, span: entry.2)
                XCTFail("Accepted invalid response \(index)")
            } catch { XCTAssertEqual(error as? DesktopUsageError, .invalidResponse, "response \(index)") }
        }
    }

    func testForbiddenAggregatePurgesBothCachesAndStopsFallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let responses = UsageRegressionResponses()
        let fixture = UsageFixture(events: (0..<6).map { .init(day: $0 + 1, hour: 1) }, endpointAvailable: true, aggregateUncoveredDays: 1)
        let transport: UsageTransport = { request, limit in
            if let reply = await responses.override(request) { return reply }
            return try await fixture.respond(request, limit: limit)
        }
        let service = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: transport)
        for calendar in [false, true] {
            let partial = try await service.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: calendar)
            XCTAssertTrue(partial.summaryIsPartial)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        let nativeReads = await fixture.requests.filter { $0.path.hasPrefix("/api/log/") || $0.path == "/api/data/self" }.count
        await responses.setAggregateStatus(403)
        for calendar in [false, true] {
            do {
                _ = try await service.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: calendar)
                XCTFail("403 returned visible usage")
            } catch { XCTAssertEqual(error as? DesktopUsageError, .forbidden) }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        let afterDenial = await fixture.requests.filter { $0.path.hasPrefix("/api/log/") || $0.path == "/api/data/self" }.count
        XCTAssertEqual(afterDenial, nativeReads)
        await fixture.setProfileStatus(503)
        for reader in [service, DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: transport)] {
            do {
                _ = try await reader.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: true)
                XCTFail("Denied account returned cached usage offline")
            } catch { XCTAssertEqual(error as? DesktopUsageError, .unavailable) }
        }
    }

    func testHistoricalHourlyGroupsSurviveAggregationAndLogRetention() async throws {
        let oldDay = period.calendar[period.calendar.count - 50]
        let overlap = period.calendar[period.calendar.count - 49]
        let missing = period.calendar[period.calendar.count - 48]
        for aggregateAvailable in [false, true] {
            let fixture = UsageFixture(events: [.init(hour: 1)])
            let transport: UsageTransport = { request, limit in
                let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let fields = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
                let start = Int64(fields["start_timestamp"] ?? "") ?? 0
                let end = Int64(fields["end_timestamp"] ?? "") ?? 0
                if request.url?.path == "/api/data/self", (start...end).contains(oldDay.start) {
                    let groups = [(oldDay.start, "old", 3), (oldDay.start, "new", 8), (overlap.start, "old", 4)]
                    return UsageFixture.json(groups.map { time, username, n -> [String: Any] in
                        ["user_id": 123, "username": username, "model_name": "gpt", "created_at": time,
                         "count": n, "token_used": n * 3, "quota": n * 2]
                    })
                }
                if request.url?.path == "/desktop/v1/usage", aggregateAvailable {
                    return UsageFixture.json(["account_id": 123, "timezone": "Asia/Shanghai", "start_timestamp": start, "end_timestamp": end,
                                              "days": [["date": overlap.id, "metrics": ["calls": 7, "tokens": 21, "quota": 14]]], "summaries": []])
                }
                return try await fixture.respond(request, limit: limit)
            }
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: transport)
            let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 2, includeCalendar: true)
            let byDate = Dictionary(uniqueKeysWithValues: report.calendar.map { ($0.id, $0) })
            XCTAssertEqual(byDate[oldDay.id]?.calls, 11)
            XCTAssertEqual(byDate[oldDay.id]?.tokens, 33)
            XCTAssertEqual(byDate[oldDay.id]?.cost, 11)
            XCTAssertEqual(byDate[overlap.id]?.calls, aggregateAvailable ? 7 : 4)
            XCTAssertNil(byDate[missing.id]?.calls)
        }
    }

    func testBroad422RetriesMonthThenExactWeekWithinBudget() async throws {
        let weekStart = period.calendar.suffix(7).first!.start
        let responses = UsageRegressionResponses(weekStart: weekStart)
        let events = (0..<8_000).map { UsageFixture.Event(day: $0 % 7, hour: 1, second: $0 % 3_600) }
        XCTAssertGreaterThan(UsageFixture.export(events: events, accountID: 123).data.count, 786_432)
        let fixture = UsageFixture(events: events, endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if let reply = await responses.override(request) { return reply }
            return try await fixture.respond(request, limit: limit)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: true)
        let requests = await responses.aggregateRanges
        XCTAssertEqual(requests.map(\.0), [period.calendar.first!.start, period.calendar.suffix(30).first!.start, weekStart])
        XCTAssertTrue(requests.allSatisfy { $0.1 == period.end })
        XCTAssertEqual(report.calls, 8_000)
        XCTAssertEqual(report.tokens, 880_000)
        XCTAssertFalse(report.summaryIsPartial)
        let count = await responses.requests
        XCTAssertLessThanOrEqual(count, UsageHTTPBudget.maxRequests)
        let bytes = await fixture.consumedBytes
        XCTAssertLessThan(bytes + 1_024, UsageHTTPBudget.maxBytes)
    }

    func testRepeatedHourlyGroupRejectedAndOwnerMismatchNeverMerged() throws {
        let window = period.window(0..<period.calendar.count)
        func row(_ owner: Int64, _ name: String) -> UsageHourlyRow {
            UsageHourlyRow(userID: owner, username: name, modelName: "gpt", createdAt: window.start, calls: 1, tokens: 2, quota: 3)
        }
        XCTAssertThrowsError(try UsageHourlyScan(rows: [row(123, "old"), row(123, "old")], window: window, accountID: 123)) { error in
            XCTAssertEqual(error as? DesktopUsageError, .invalidResponse)
        }
        XCTAssertThrowsError(try UsageHourlyScan(rows: [row(123, "old"), row(124, "new")], window: window, accountID: 123)) { error in
            XCTAssertEqual(error as? DesktopUsageError, .accountMismatch)
        }
    }
}

private actor UsageRegressionResponses {
    private(set) var requests = 0
    private(set) var aggregateRanges: [(Int64, Int64)] = []
    private let weekStart: Int64?
    private var status: Int?

    init(weekStart: Int64? = nil) { self.weekStart = weekStart }
    func setAggregateStatus(_ value: Int) { status = value }

    func override(_ request: URLRequest) -> UsageHTTPResponse? {
        requests += 1
        guard let url = request.url, url.path == "/desktop/v1/usage" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        let start = Int64(query["start_timestamp"]!)!, end = Int64(query["end_timestamp"]!)!
        aggregateRanges.append((start, end))
        let limited = weekStart.map { start < $0 } ?? false
        guard let code = limited ? 422 : status else { return nil }
        let errorCode = code == 403 ? "DESKTOP_USAGE_FORBIDDEN" : "DESKTOP_USAGE_LIMIT"
        return UsageHTTPResponse(status: code, mediaType: "application/json", data: Data("{\"success\":false,\"code\":\"\(errorCode)\"}".utf8))
    }
}
