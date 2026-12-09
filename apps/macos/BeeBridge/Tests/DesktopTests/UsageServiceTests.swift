import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageAggregationTests: XCTestCase {
    func testExactFormattingAndRollover() {
        XCTAssertEqual(formatTokens(nil), "—")
        XCTAssertEqual(formatTokens(999), "999")
        XCTAssertEqual(formatTokens(1_005), "1.01K")
        XCTAssertEqual(formatTokens(999_994), "999.99K")
        XCTAssertEqual(formatTokens(999_995), "1.00M")
        XCTAssertEqual(formatTokens(999_995_000), "1.00B")
        XCTAssertEqual(formatTokens(.max), "9.22E")
        XCTAssertEqual(formatUSD(nil), "—")
        XCTAssertEqual(formatUSD(0), "$0.00")
        XCTAssertEqual(formatUSD(Decimal(string: "9007199254740993.125")), "$9,007,199,254,740,993.13")
    }

    func testShanghaiMondayStartAndMidnight() throws {
        let iso = ISO8601DateFormatter()
        let sunday = UsagePeriod(now: try XCTUnwrap(iso.date(from: "2026-12-06T15:59:59Z")))
        XCTAssertEqual(sunday.calendar.count, 53 * 7)
        XCTAssertEqual(sunday.today.id, "2026-12-06")
        XCTAssertEqual(sunday.calendar.first?.id, "2025-12-01")
        let monday = UsagePeriod(now: try XCTUnwrap(iso.date(from: "2026-12-06T16:00:00Z")))
        XCTAssertEqual(monday.calendar.count, 52 * 7 + 1)
        XCTAssertEqual(monday.today.id, "2026-12-07")
        XCTAssertEqual(monday.calendar.first?.id, "2025-12-08")
        let prior = monday.window(0..<(monday.calendar.count - 1))
        XCTAssertEqual(prior.end, monday.today.start - 1)
        XCTAssertEqual(prior.day(at: prior.end), "2026-12-06")
        XCTAssertNil(prior.day(at: monday.today.start))
    }

    func testPairedCacheMetricsAndExactTokenTotals() throws {
        let rows = [
            UsageFixture.Event(hour: 1, model: "gpt", prompt: 9_007_199_254_740_993, completion: 2, other: #"{"cache_tokens":"0"}"#),
            UsageFixture.Event(hour: 2, model: "gpt", prompt: 200, completion: 3, other: #"{"cache_tokens":20}"#),
            UsageFixture.Event(hour: 3, model: "claude", prompt: 50, completion: 7, other: #"{"usage_semantic":"anthropic","cache_tokens":30,"cache_creation_tokens":20,"cache_creation_tokens_5m":20}"#),
            UsageFixture.Event(hour: 4, model: "gpt", prompt: 100, completion: 1, other: #"{"cache_tokens":0}"#),
            UsageFixture.Event(hour: 5, model: "gpt", prompt: 100_000, completion: 0, other: #"{"cache_tokens":100001}"#),
            UsageFixture.Event(hour: 6, model: "claude", prompt: 300_000, completion: 0, other: #"{"claude":true,"cache_tokens":10}"#),
            UsageFixture.Event(hour: 7, model: "claude", prompt: 200_000, completion: 0, other: #"{"usage_semantic":"anthropic","cache_tokens":7}"#),
            UsageFixture.Event(hour: 8, model: "gpt", prompt: 200_000, completion: 0, other: #"{"cache_tokens":true}"#)
        ]
        let period = UsagePeriod(now: UsageFixture.now)
        let window = period.window((period.calendar.count - 7)..<period.calendar.count)
        var scan = UsageLogScan(window: window, accountID: 123, recentStart: window.start, countsModels: true)
        try scan.readExport(UsageFixture.export(events: rows, accountID: 123))
        XCTAssertEqual(scan.summary(recent: true).cacheCounts?.read, 50)
        XCTAssertEqual(scan.summary(recent: true).cacheCounts?.input, 400)
        XCTAssertEqual(scan.summary(recent: true).cacheCounts?.rate, Decimal(string: "12.5"))
        XCTAssertEqual(scan.totals.tokens, 9_007_199_255_541_356)
        XCTAssertEqual(scan.models["claude"]?.calls, 3)
    }

    func testExportRejectsWrongFooterIDAndAccount() throws {
        let period = UsagePeriod(now: UsageFixture.now)
        let window = period.window((period.calendar.count - 7)..<period.calendar.count)
        let row = UsageFixture.Event(hour: 1)
        var scan = UsageLogScan(window: window, accountID: 123, recentStart: window.start, countsModels: true)
        XCTAssertThrowsError(try scan.readExport(UsageFixture.export(events: [row], accountID: 123, footer: 0)))
        scan = UsageLogScan(window: window, accountID: 123, recentStart: window.start, countsModels: true)
        XCTAssertThrowsError(try scan.readExport(UsageFixture.export(events: [row], accountID: 123, footer: -1)))
        scan = UsageLogScan(window: window, accountID: 123, recentStart: window.start, countsModels: true)
        XCTAssertThrowsError(try scan.readExport(UsageFixture.export(events: [row], accountID: 42))) { error in
            XCTAssertEqual(error as? DesktopUsageError, .accountMismatch)
        }
    }
}

final class UsageServiceTests: XCTestCase {
    func testNewAPIShellAndMissingRouteUseSameNativeSelfReads() async throws {
        let events = (0..<7).map { UsageFixture.Event(day: $0, hour: 1) }
        for aggregate in [UsageFixture.newAPIShell, UsageFixture.http(status: 404)] {
            let fixture = UsageFixture(events: events, aggregateOverride: aggregate)
            let report = try await usageService(fixture).load(accountID: 123, pat: "synthetic-a", days: 7,
                                                              quotaPerUSD: 500_000, includeCalendar: false)
            XCTAssertEqual(report.calls, 7)
            XCTAssertEqual(report.cacheRate, 10)
            let requests = await fixture.requests
            XCTAssertEqual(requests.map(\.path), ["/api/user/self", "/desktop/v1/usage", "/api/status",
                                                    "/api/data/self", "/api/log/self/stat", "/api/log/self/export"])
            XCTAssertTrue(requests.filter { $0.path != "/api/status" }.allSatisfy { $0.auth == "Bearer synthetic-a" })
        }
    }

    func testOverviewUsesCompleteAndCachedTotalsBeforeAnObservedPartialSnapshot() async throws {
        let yesterday = UsageFixture.Event(day: 1, hour: 10, quota: 750_000)
        let today = UsageFixture.Event(hour: 10, quota: 2_230_000)
        let fixture = UsageFixture(events: [yesterday, today], endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }) { request, limit in
            if request.url?.path == "/api/log/self/stat" { return UsageFixture.http(status: 503) }
            return try await fixture.respond(request, limit: limit)
        }
        let full = try await service.overview(accountID: 123, pat: "synthetic-a", quotaPerUSD: 500_000, force: false)
        XCTAssertEqual(formatUSD(full.cost), "$5.96")
        XCTAssertNil(full.overviewSpendNote)
        XCTAssertFalse(full.isStale)
        let initialRequests = await fixture.requests.map(\.path)
        XCTAssertEqual(initialRequests, ["/api/user/self", "/desktop/v1/usage"])

        await fixture.setUncoveredDays(1)
        let cached = try await service.overview(accountID: 123, pat: "synthetic-a", quotaPerUSD: 500_000, force: true)
        XCTAssertEqual(formatUSD(cached.cost), "$5.96")
        XCTAssertTrue(cached.isStale)
        let afterRefresh = await fixture.requests.count
        let reopened = try await service.overview(accountID: 123, pat: "synthetic-a", quotaPerUSD: 500_000, force: false)
        let afterReopening = await fixture.requests.count
        XCTAssertEqual(afterReopening, afterRefresh)
        XCTAssertEqual(reopened.cost, cached.cost)

        await fixture.replace(events: [.init(day: 1, hour: 10, quota: 4_500_000)])
        let partial = try await service.overview(accountID: 123, pat: "synthetic-a", quotaPerUSD: 500_000, force: true)
        XCTAssertEqual(formatUSD(partial.cost), "$9.00")
        XCTAssertEqual(partial.overviewSpendNote, "已记录小计")
        XCTAssertFalse(partial.isStale)
        XCTAssertNil(partial.daily.last?.cost)
        await fixture.setProfileStatus(503)
        let fromCache = try await service.overview(accountID: 123, pat: "synthetic-a", quotaPerUSD: 500_000, force: true)
        XCTAssertEqual(fromCache.cost, partial.cost)
        XCTAssertEqual(fromCache.overviewSpendNote, "已记录小计")
    }

    func testAggregateErrorsDoNotTriggerNativeFallback() async throws {
        let shell = UsageFixture.newAPIShell.data
        let altered = String(decoding: shell, as: UTF8.self)
            .replacingOccurrences(of: "</body>", with: "<p>Sign in again</p></body>")
        let cases: [(UsageHTTPResponse, DesktopUsageError)] = [
            (.init(status: 401, mediaType: "text/html", data: shell), .unauthorized),
            (.init(status: 403, mediaType: "text/html", data: shell), .forbidden),
            (.init(status: 503, mediaType: "text/html", data: shell), .unavailable),
            (.init(status: 200, mediaType: "text/html", data: Data(altered.utf8)), .invalidResponse),
            (.init(status: 200, mediaType: "text/html", data: Data("<html><title>New API</title></html>".utf8)), .invalidResponse),
            (.init(status: 200, mediaType: "application/json", data: shell), .invalidResponse),
            (.init(status: 200, mediaType: "application/json", data: Data("{invalid".utf8)), .invalidResponse),
            (UsageFixture.json(["account_id": 124, "timezone": "Asia/Shanghai", "start_timestamp": 0,
                                "end_timestamp": 0, "days": [], "summaries": []]), .accountMismatch)
        ]
        for (reply, expected) in cases {
            let fixture = UsageFixture(events: [], aggregateOverride: reply)
            do {
                _ = try await usageService(fixture).load(accountID: 123, pat: "synthetic-a", days: 7,
                                                         quotaPerUSD: nil, includeCalendar: false)
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? DesktopUsageError, expected) }
            let paths = await fixture.requests.map(\.path)
            XCTAssertEqual(paths, ["/api/user/self", "/desktop/v1/usage"])
        }
    }

    func testCompleteExportUsesWindowTotalsAndPreservesUnknownHistory() async throws {
        let events: [UsageFixture.Event] = (0..<30).map { offset in
            offset < 7 ? .init(day: offset, hour: 1, model: "claude", quota: 500_000, prompt: 1_000, other: #"{"cache_tokens":0}"#)
                       : .init(day: offset, hour: 3, model: "gpt", quota: 750_000, prompt: 50, other: #"{"cache_tokens":10}"#)
        }
        let fixture = UsageFixture(events: events)
        let service = usageService(fixture)
        let ratio: Decimal = 500_000
        let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: ratio, includeCalendar: true)
        XCTAssertEqual(week.calls, 7)
        XCTAssertEqual(week.tokens, 7_070)
        XCTAssertEqual(week.cost, 7)
        XCTAssertEqual(week.cacheRate, 0)
        XCTAssertEqual(week.models.map(\.id), ["claude"])
        XCTAssertEqual(week.daily.count, 7)
        XCTAssertEqual(week.daily.first?.calls, 1)
        XCTAssertEqual(week.daily.last?.calls, 1)
        XCTAssertEqual(week.calendar.first?.calls, nil)
        XCTAssertNil(week.calendar.dropLast(40).last?.calls)
        XCTAssertEqual(week.calendar.dropLast(39).last?.calls, nil)
        XCTAssertFalse(week.isStale)

        let month = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: nil, includeCalendar: false)
        XCTAssertEqual(month.calls, 30)
        XCTAssertEqual(month.tokens, 8_450)
        XCTAssertNil(month.cost)
        XCTAssertEqual(month.daily.count, 30)
        XCTAssertEqual(month.calendar.count, 0)
        XCTAssertEqual(month.models.map(\.id), ["claude", "gpt"])
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "/api/user/self" }.count, 1)
        XCTAssertEqual(requests.filter { $0.path == "/api/log/self/stat" }.count, 1)
        XCTAssertTrue(requests.filter { $0.path == "/api/log/self/export" }.allSatisfy { $0.consume && $0.auth == "Bearer synthetic-a" })
        XCTAssertTrue(requests.filter { $0.path == "/api/status" }.allSatisfy { $0.auth == nil })
        let hourly = requests.filter { $0.path == "/api/data/self" }.prefix(2)
        XCTAssertEqual(hourly.count, 2)
        XCTAssertTrue(hourly.first!.start == hourly.last!.end + 1)
    }

    func testSparseNativeLogsPublishOnlyRecordedDates() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 45, hour: 2)])
        let service = usageService(fixture)
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertTrue(report.summaryIsPartial)
        XCTAssertEqual(report.calls, 1)
        XCTAssertEqual(report.tokens, 110)
        XCTAssertEqual(report.cost, Decimal(170) / 500_000)
        XCTAssertEqual(report.cacheRate, 10)
        XCTAssertEqual(report.models.map(\.id), ["gpt"])
        XCTAssertNil(report.daily.first?.calls)
        XCTAssertEqual(report.daily.last?.calls, 1)
        XCTAssertEqual(report.calendar.dropLast(45).last?.calls, 1)
        XCTAssertNil(report.calendar.dropLast(44).last?.calls)
        let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: nil, includeCalendar: false)
        XCTAssertTrue(week.summaryIsPartial)
        XCTAssertEqual(week.calls, 1)
        XCTAssertEqual(week.cacheRate, 10)
        XCTAssertEqual(week.models.map(\.id), ["gpt"])
        XCTAssertNil(week.daily.first?.calls)
    }

    func testCoveragePolicyAndVerifiedEmptyRange() async throws {
        let fixture = UsageFixture(events: [], maxRange: 8)
        let service = usageService(fixture)
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertNil(report.calls)
        XCTAssertNil(report.tokens)
        XCTAssertNil(report.cacheRate)
        XCTAssertNil(report.daily.first?.calls)
        XCTAssertNil(report.daily.last?.calls)
        let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: false)
        XCTAssertNil(week.calls)
        XCTAssertNil(week.cacheRate)
        let verifiedEmpty = usageService(UsageFixture(events: [], endpointAvailable: true))
        let empty = try await verifiedEmpty.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(empty.calls, 0)
        XCTAssertEqual(empty.tokens, 0)
        XCTAssertEqual(empty.cost, 0)
        XCTAssertNil(empty.cacheRate)
    }

    func testConcurrentDisjointOverviewRangesBothFinish() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 15, hour: 1)], endpointAvailable: true)
        await fixture.holdProfile()
        defer { Task { await fixture.releaseProfile() } }
        let service = usageService(fixture)
        let week = Task { try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: false) }
        await fixture.waitUntilProfileRequested()
        let month = Task { try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 1, includeCalendar: false) }
        try await Task.sleep(for: .milliseconds(50))
        await fixture.releaseProfile()
        let weekReport = try await week.value
        let monthReport = try await month.value
        XCTAssertEqual(weekReport.calls, 1)
        XCTAssertEqual(monthReport.calls, 2)
    }

    func testConcurrentRangesAndExplicitRefreshReplaceLateRows() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        await fixture.holdProfile()
        defer { Task { await fixture.releaseProfile() } }
        let service = usageService(fixture)
        let week = Task { try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true) }
        await fixture.waitUntilProfileRequested()
        let month = Task { try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 500_000, includeCalendar: true) }
        try await Task.sleep(for: .milliseconds(50))
        await fixture.releaseProfile()
        let weekReport = try await week.value
        let monthReport = try await month.value
        XCTAssertEqual(weekReport.calls, 1)
        XCTAssertEqual(monthReport.calls, 1)
        let first = await fixture.requests
        XCTAssertEqual(first.filter { $0.path == "/api/user/self" }.count, 1)
        await fixture.replace(events: [.init(hour: 1), .init(day: 3, hour: 1, prompt: 22)])
        let refresh = try await service.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(refresh.calls, 2)
        XCTAssertEqual(refresh.daily.dropLast(3).last?.calls, 1)
        let afterRefresh = await fixture.requests
        XCTAssertEqual(afterRefresh.filter { $0.path == "/api/user/self" }.count, 2)
    }

    func testDiskFallbackIsAccountIsolatedAndNeverStoresRawLogOrPAT() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: (0..<7).map { offset in
            .init(day: offset, hour: 1, other: #"{"cache_tokens":0,"private_note":"SYNTHETIC_RAW_LOG_VALUE"}"#)
        })
        let initial = usageService(fixture, directory: directory)
        _ = try await initial.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names, ["123-calendar.json"])
        let url = directory.appendingPathComponent(try XCTUnwrap(names.first))
        let cached = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(cached.contains("synthetic-a"))
        XCTAssertFalse(cached.contains("SYNTHETIC_RAW_LOG_VALUE"))
        let metadata = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(metadata[.posixPermissions] as? Int, 0o600)
        await fixture.setProfileStatus(503)
        let restarted = usageService(fixture, directory: directory)
        let stale = try await restarted.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.calls, 7)
        do {
            _ = try await restarted.load(accountID: 124, pat: "synthetic-b", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
            XCTFail("An unrelated account must not see the cached data")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .unavailable) }
        await fixture.setProfileStatus(401)
        do {
            _ = try await restarted.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
            XCTFail("An expired credential must not return the cached data")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .unauthorized) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCredentialChangeFencesTheOlderFlight() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        await fixture.holdProfile()
        defer { Task { await fixture.releaseProfile() } }
        let service = usageService(fixture)
        let older = Task { try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: nil, includeCalendar: true) }
        await fixture.waitUntilProfileRequested()
        let replacement = Task { try await service.load(accountID: 123, pat: "synthetic-rotated", days: 30, quotaPerUSD: nil, includeCalendar: true) }
        try await Task.sleep(for: .milliseconds(50))
        await fixture.releaseProfile()
        let latest = try await replacement.value
        XCTAssertEqual(latest.calls, 1)
        do {
            _ = try await older.value
            XCTFail("The old credential flight must be superseded")
        } catch { XCTAssertTrue(error is CancellationError) }
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "/api/user/self" }.count, 2)
        XCTAssertFalse(requests.contains { $0.path != "/api/user/self" && $0.auth == "Bearer synthetic-a" })
    }

    func testCachedOpeningReloadsOnlyRecentDatesAndExplicitRefreshReloadsHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 45, hour: 2)], endpointAvailable: true)
        let firstRun = usageService(fixture, directory: directory)
        let first = try await firstRun.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(first.calendar.dropLast(45).last?.calls, 1)
        await fixture.replace(events: [.init(hour: 1), .init(day: 45, hour: 2), .init(day: 45, hour: 3)])
        let restart = usageService(fixture, directory: directory)
        let reopened = try await restart.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(reopened.calendar.dropLast(45).last?.calls, 1)
        let refreshed = try await restart.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(refreshed.calendar.dropLast(45).last?.calls, 2)
        let requests = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.first?.start, requests.last?.start)
        XCTAssertEqual(requests[1].start, UsagePeriod(now: UsageFixture.now).calendar.suffix(7).first?.start)
    }

    func testExplicitCoverageWithdrawalReplacesOlderTotalsInCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        let service = usageService(fixture, directory: directory)
        let complete = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: nil, includeCalendar: true)
        XCTAssertEqual(complete.calls, 1)
        await fixture.setUncoveredDays(1)
        let partial = try await service.refresh(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: nil, includeCalendar: true)
        XCTAssertFalse(partial.isStale)
        XCTAssertTrue(partial.summaryIsPartial)
        XCTAssertEqual(partial.calls, 0)
        XCTAssertNil(partial.daily.last?.calls)
        await fixture.setProfileStatus(503)
        let restarted = usageService(fixture, directory: directory)
        let stale = try await restarted.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: nil, includeCalendar: true)
        XCTAssertTrue(stale.isStale)
        XCTAssertTrue(stale.summaryIsPartial)
        XCTAssertEqual(stale.calls, 0)
        XCTAssertNil(stale.daily.last?.calls)
    }

    private func usageService(_ fixture: UsageFixture, directory: URL? = nil) -> DesktopUsageService {
        DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: { try await fixture.respond($0, limit: $1) })
    }
}
