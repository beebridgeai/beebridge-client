import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageRangeTests: XCTestCase {
    private let period = UsagePeriod(now: UsageFixture.now)

    func testRollingAndCalendarDaysUseTheirOwnExactTotals() async throws {
        let events: [UsageFixture.Event] = [
            .init(day: 1, hour: 15, second: 2_939, model: "before"),
            .init(day: 1, hour: 15, second: 2_940, model: "previous", quota: 7, prompt: 22, completion: 2),
            .init(hour: 15, second: 2_939, model: "current", quota: 19, prompt: 45, completion: 3),
            .init(hour: 15, second: 2_940, model: "at-end", other: #"{"cache_tokens":0}"#),
            .init(day: 29, hour: 1), .init(day: 30, hour: 1)
        ]
        let fixture = UsageFixture(events: events, endpointAvailable: true)
        let service = usageService(fixture)
        let rolling = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 2, calendarSpan: .month)
        let rollingStart = period.end - 86_400
        XCTAssertEqual(rolling.intervalStart, Date(timeIntervalSince1970: Double(rollingStart)))
        XCTAssertEqual(rolling.intervalEnd, UsageFixture.now)
        XCTAssertEqual(rolling.hourly.count, 25)
        XCTAssertEqual(rolling.hourly.first?.start, rollingStart)
        XCTAssertEqual(rolling.hourly.first?.end, period.today.start - 8 * 3_600)
        XCTAssertEqual(rolling.hourly.first?.cost, Decimal(7) / 2)
        XCTAssertEqual(rolling.hourly.last?.start, period.today.start + 15 * 3_600)
        XCTAssertEqual(rolling.hourly.last?.end, period.end)
        XCTAssertEqual(rolling.hourly.last?.cost, Decimal(19) / 2)
        XCTAssertTrue(zip(rolling.hourly, rolling.hourly.dropFirst()).allSatisfy { $0.end == $1.start })
        XCTAssertEqual(rolling.daily.map(\.id), ["2026-12-06", "2026-12-07"])
        XCTAssertEqual(rolling.daily.map(\.calls), [1, 1])
        XCTAssertEqual(rolling.calls, 2)
        XCTAssertEqual(rolling.tokens, 72)
        XCTAssertEqual(rolling.cost, 13)
        XCTAssertEqual(rolling.cacheRate, Decimal(2_000) / 67)
        XCTAssertEqual(rolling.models.map(\.id), ["current", "previous"])
        XCTAssertEqual(rolling.calendar.map(\.id), period.calendar.suffix(30).map(\.id))
        XCTAssertEqual(rolling.calendar.suffix(2).map(\.calls), [2, 2])
        XCTAssertEqual(rolling.calendar.first?.calls, 1)

        let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertEqual(today.intervalStart, Date(timeIntervalSince1970: Double(period.today.start)))
        XCTAssertEqual(today.daily.map(\.id), ["2026-12-07"])
        XCTAssertEqual(today.calls, 2)
        XCTAssertEqual(today.hourly.count, 16)
        XCTAssertEqual(today.hourly.first?.start, period.today.start)
        XCTAssertEqual(today.hourly.last?.end, period.end + 1)
        XCTAssertEqual(today.hourly.last?.cost, Decimal(189) / 2)
        XCTAssertEqual(today.intervalEnd, Date(timeIntervalSince1970: Double(period.end + 1)))
        XCTAssertEqual(today.models.map(\.id), ["at-end", "current"])
        let yesterday = try await service.load(accountID: 123, pat: "synthetic-a", range: .yesterday, quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertEqual(yesterday.intervalEnd, today.intervalStart)
        XCTAssertEqual(yesterday.daily.map(\.id), ["2026-12-06"])
        XCTAssertEqual(yesterday.calls, 2)
        XCTAssertEqual(yesterday.hourly.count, 24)
        XCTAssertEqual(yesterday.hourly.first?.start, period.today.start - 86_400)
        XCTAssertEqual(yesterday.hourly.last?.end, period.today.start)
        XCTAssertEqual(yesterday.hourly.first { $0.start == period.today.start - 9 * 3_600 }?.cost, Decimal(177) / 2)
        XCTAssertEqual(yesterday.models.map(\.id), ["before", "previous"])
        XCTAssertEqual(yesterday.calendar.map(\.calls), rolling.calendar.map(\.calls))

        let requests = await fixture.requests
        let exports = requests.filter { $0.path == "/api/log/self/export" }
        XCTAssertEqual(exports.map(\.start), [rollingStart, period.today.start, period.today.start - 86_400])
        XCTAssertEqual(exports.map(\.end), [period.end - 1, period.end, period.today.start - 1])
        XCTAssertTrue(exports.allSatisfy { $0.consume && $0.auth == "Bearer synthetic-a" })
        let monthStart = rolling.calendar.first.map(\.id)
        XCTAssertEqual(monthStart, "2026-11-08")
        let lowerBound = period.today.start - 29 * 86_400
        XCTAssertTrue(requests.filter { $0.start > 0 }.allSatisfy { $0.start >= lowerBound })
        XCTAssertEqual(requests.filter { $0.path == "/desktop/v1/usage" && $0.start == lowerBound }.count, 1)
    }

    func testMidnightRollingWindowHasOnlyYesterdayWhileTodayIncludesMidnight() async throws {
        let midnight = Date(timeIntervalSince1970: Double(period.today.start))
        let fixture = UsageFixture(events: [.init(day: 1, hour: 0), .init(day: 1, hour: 23, second: 3_599), .init(hour: 0)],
                                   endpointAvailable: true)
        let service = usageService(fixture, now: { midnight })
        let rolling = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(rolling.daily.map(\.id), ["2026-12-06"])
        XCTAssertEqual(rolling.calls, 2)
        let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(today.daily.map(\.id), ["2026-12-07"])
        XCTAssertEqual(today.calls, 1)
    }

    func testUnavailableDetailNeverUsesTheTwoPartialHoursOrMakesAnEmptyReportZero() async throws {
        let fixture = UsageFixture(events: [
            .init(day: 1, hour: 15, second: 2_939, model: "outside"),
            .init(day: 1, hour: 15, second: 2_940, model: "partial-start"),
            .init(hour: 14, model: "complete-hour"),
            .init(hour: 15, model: "partial-end")
        ], footerAdjustment: 1)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/log/self" { return UsageFixture.http(status: 404) }
            return try await fixture.respond(request, limit: limit)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(report.calls, 1)
        XCTAssertEqual(report.tokens, 110)
        XCTAssertEqual(report.callsScope, .completeHours)
        XCTAssertEqual(report.tokensScope, .completeHours)
        XCTAssertEqual(report.cost, 510)
        XCTAssertEqual(report.costScope, .consumptionLogs)
        XCTAssertNil(report.cacheRate)
        XCTAssertTrue(report.summaryIsPartial)
        XCTAssertEqual(report.daily.map(\.calls), [nil, 1])
        XCTAssertEqual(report.models.map(\.id), ["complete-hour"])
        XCTAssertEqual(report.calendar.suffix(2).map(\.calls), [2, 2])
        let hourly = await fixture.requests.filter { $0.path == "/api/data/self" }
        XCTAssertTrue(hourly.contains { $0.start == period.end - 86_400 + 660 && $0.end == period.end - 2_941 })
        XCTAssertNil(report.hourly.first?.cost)
        XCTAssertNil(report.hourly.last?.cost)
        let completeHour = period.today.start + 14 * 3_600
        XCTAssertEqual(report.hourly.filter { $0.cost != nil }.map(\.start), [completeHour])
        XCTAssertEqual(report.hourly.first { $0.start == completeHour }?.cost, 170)

        let empty = try await usageService(UsageFixture(events: [])).load(accountID: 123, pat: "synthetic-a", range: .yesterday,
                                                                         quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertNil(empty.calls)
        XCTAssertNil(empty.tokens)
        XCTAssertNil(empty.cost)
        XCTAssertNil(empty.cacheRate)
        XCTAssertNil(empty.daily.first?.calls)
        XCTAssertNil(empty.calendar.dropLast().last?.calls)
        XCTAssertEqual(empty.hourly.count, 24)
        XCTAssertTrue(empty.hourly.allSatisfy { $0.cost == nil })
    }

    func testSummaryRangeAndCalendarSpanCanChangeIndependently() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 15, hour: 1), .init(day: 45, hour: 1)], endpointAvailable: true)
        let service = usageService(fixture)
        let week = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(week.daily.count, 7)
        XCTAssertEqual(week.calls, 1)
        let month = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(month.daily.count, 30)
        XCTAssertEqual(month.calls, 2)
        XCTAssertEqual(month.calendar.map(\.calls), week.calendar.map(\.calls))
        let year = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(year.daily.count, 1)
        XCTAssertEqual(year.calls, 1)
        XCTAssertEqual(year.calendar.count, period.calendar.count)
        XCTAssertEqual(year.calendar.dropLast(45).last?.calls, 1)
        let yearMonth = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(yearMonth.calls, 2)
        XCTAssertEqual(yearMonth.calendar.map(\.calls), year.calendar.map(\.calls))
        let aggregates = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(aggregates.map(\.start), [period.calendar.suffix(30).first!.start, period.calendar.first!.start])
    }

    func testNewCredentialCannotOpenAnotherCredentialsDiskCalendarOrSummaryOffline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        let first = usageService(fixture, directory: directory)
        let original = try await first.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(original.calls, 1)
        await fixture.setProfileStatus(503)
        let restarted = usageService(fixture, directory: directory)
        let stale = try await restarted.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.calls, 1)
        XCTAssertEqual(stale.intervalStart, original.intervalStart)
        XCTAssertEqual(stale.intervalEnd, original.intervalEnd)
        do {
            _ = try await restarted.load(accountID: 123, pat: "synthetic-rotated", range: .today, quotaPerUSD: 1, calendarSpan: .month)
            XCTFail("A different unverified PAT returned cached usage")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .unavailable) }
    }

    func testOnlyExplicitlyCoveredEmptyDatesProduceShortRangeZeros() async throws {
        let verified = UsageFixture(events: [], endpointAvailable: true)
        let today = try await usageService(verified).load(accountID: 123, pat: "synthetic-a", range: .today,
                                                          quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(today.calls, 0)
        XCTAssertEqual(today.tokens, 0)
        XCTAssertEqual(today.cost, 0)
        XCTAssertNil(today.cacheRate)
        XCTAssertEqual(today.daily.first?.calls, 0)
        XCTAssertEqual(today.hourly.count, 16)
        XCTAssertTrue(today.hourly.allSatisfy { $0.cost == 0 })

        let native = UsageFixture(events: [.init(hour: 1)])
        let rolling = try await usageService(native).load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                          quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(rolling.calls, 1)
        XCTAssertTrue(rolling.summaryIsPartial)
        XCTAssertEqual(rolling.daily.map(\.calls), [nil, 1])
        XCTAssertNil(rolling.hourly.first?.cost)
        XCTAssertEqual(rolling.hourly.first { $0.start == period.today.start + 2 * 3_600 }?.cost, 0)
    }

    func testWeekLimitOnCalendarAggregateKeepsBoundedMonthReads() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 29, hour: 1), .init(day: 30, hour: 1)],
                                   endpointAvailable: true)
        let weekStart = period.calendar.suffix(7).first!.start
        let monthStart = period.calendar.suffix(30).first!.start
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "start_timestamp" }?.value.flatMap(Int64.init)
            if request.url?.path == "/desktop/v1/usage", let start, start < weekStart {
                return UsageFixture.http(status: 422)
            }
            return try await fixture.respond(request, limit: limit)
        })
        let summary = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                             quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(summary.calls, 2)
        XCTAssertEqual(summary.daily.first?.calls, 1)
        XCTAssertEqual(summary.calendar.first?.calls, 1)
        let requests = await fixture.requests
        XCTAssertTrue(requests.filter { $0.start > 0 }.allSatisfy { $0.start >= monthStart })
        XCTAssertLessThanOrEqual(requests.count + 1, UsageHTTPBudget.maxRequests)

        let short = try await service.refresh(accountID: 123, pat: "synthetic-a", range: .today,
                                              quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(short.calls, 1)
        XCTAssertEqual(short.calendar.first?.calls, 1)
    }

    func testWholeDayTotalsRemainAvailableWhenLogDetailsExceedTheBudget() async throws {
        let fixture = UsageFixture(events: [.init(day: 1, hour: 10), .init(hour: 15, second: 2_939)], endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/log/self/export" { throw DesktopUsageError.overBudget }
            if request.url?.path == "/api/log/self" { return UsageFixture.http(status: 404) }
            return try await fixture.respond(request, limit: limit)
        })
        let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertEqual(today.calls, 1)
        XCTAssertEqual(today.tokens, 110)
        XCTAssertEqual(today.cost, 85)
        XCTAssertEqual(today.daily.first?.calls, 1)
        XCTAssertTrue(today.models.isEmpty)
        XCTAssertFalse(today.hourly.isEmpty)
        XCTAssertTrue(today.hourly.allSatisfy { $0.cost == nil })
        XCTAssertNil(today.cacheRate)

        let rolling = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertNil(rolling.calls)
        XCTAssertNil(rolling.tokens)
        XCTAssertEqual(rolling.cost, 85)
        XCTAssertEqual(rolling.costScope, .consumptionLogs)
        XCTAssertNil(rolling.cacheRate)
        XCTAssertEqual(rolling.daily.map(\.calls), [nil, nil])
    }

    func testLegacyYearSnapshotMigratesAfterVerificationAndKeepsNewestRecentDay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let historicalDay = period.calendar.dropLast(45).last!.id
        let old = directory.appendingPathComponent("123-calendar.json")
        let legacy = """
        {"accountID":123,"updatedAt":\(UsageFixture.now.timeIntervalSinceReferenceDate),"latestDay":"2026-12-07",
        "daily":{"\(historicalDay)":{"calls":7,"tokens":8,"quota":9},"2026-12-07":{"calls":17,"tokens":18,"quota":19}},"summaries":{}}
        """
        try Data(legacy.utf8).write(to: old)
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        let service = usageService(fixture, directory: directory)
        let verified = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(verified.calendar.dropLast(45).last?.calls, 7)
        XCTAssertEqual(verified.calendar.last?.calls, 1)
        let firstRequests = await fixture.requests
        XCTAssertEqual(firstRequests.filter { $0.path == "/desktop/v1/usage" }.map(\.start), [period.calendar.suffix(7).first!.start])
        await fixture.setProfileStatus(503)
        let restarted = usageService(fixture, directory: directory)
        let stale = try await restarted.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.calls, 1)
        XCTAssertEqual(stale.calendar.dropLast(45).last?.calls, 7)
        XCTAssertEqual(stale.calendar.last?.calls, 1)
    }

    func testRollingSnapshotsKeepBoundsAndDoNotSatisfyTheNextRollingSecond() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(day: 1, hour: 15, second: 2_940), .init(hour: 15, second: 2_940)],
                                   endpointAvailable: true)
        let service = usageService(fixture, now: { clock.now() })
        let first = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        clock.advance()
        let shifted = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(first.daily.map(\.calls), [1, nil])
        XCTAssertEqual(shifted.daily.map(\.calls), [nil, 1])
        XCTAssertEqual(shifted.intervalEnd, UsageFixture.now.addingTimeInterval(1))
        await fixture.setProfileStatus(503)
        clock.advance()
        let offline = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(offline.isStale)
        XCTAssertEqual(offline.intervalStart, shifted.intervalStart)
        XCTAssertEqual(offline.intervalEnd, shifted.intervalEnd)
        XCTAssertEqual(offline.hourly.map(\.start), shifted.hourly.map(\.start))
        XCTAssertEqual(offline.hourly.map(\.cost), shifted.hourly.map(\.cost))
    }

    func testYearLimitRetriesTheMonthBeforeUsingTheNativeWeekLimit() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 15, hour: 1)], maxRange: 7, endpointAvailable: true)
        let monthStart = period.calendar.suffix(30).first!.start
        let attempts = UsageAggregateStarts()
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if let url = request.url, url.path == "/desktop/v1/usage",
               let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "start_timestamp" })?.value,
               let start = Int64(value) {
                await attempts.record(start)
                if start < monthStart { return UsageFixture.http(status: 422) }
            }
            return try await fixture.respond(request, limit: limit)
        })
        let month = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        let year = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(month.calls, 2)
        XCTAssertEqual(year.calls, 2)
        XCTAssertEqual(year.calendar.dropLast(15).last?.calls, 1)
        XCTAssertEqual(year.calendar.count, period.calendar.count)
        let starts = await attempts.values
        XCTAssertEqual(starts, [monthStart, period.calendar.first!.start, monthStart])
    }

    func testSummarySwitchRefreshesRecentFullDatesWithoutFetchingTheYearAgain() async throws {
        for span in UsageCalendarSpan.allCases {
            let clock = TestClock()
            let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 1, hour: 1), .init(day: 15, hour: 1), .init(day: 45, hour: 1)],
                                       endpointAvailable: true)
            let service = usageService(fixture, now: { clock.now() })
            let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: span)
            XCTAssertEqual(initial.calendar.last?.calls, 1)
            clock.advance(by: 300)
            await fixture.replace(events: [.init(hour: 1), .init(hour: 2), .init(day: 1, hour: 1),
                                           .init(day: 15, hour: 1), .init(day: 45, hour: 1)])
            let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: span)
            XCTAssertEqual(today.calls, 2)
            XCTAssertEqual(today.calendar.last?.calls, 2)
            XCTAssertFalse(today.isStale)
            let rolling = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: span)
            XCTAssertEqual(rolling.daily.first?.calls, nil)
            XCTAssertEqual(rolling.calendar.dropLast().last?.calls, 1)
            XCTAssertEqual(rolling.calendar.last?.calls, 2)
            if span == .year { XCTAssertEqual(rolling.calendar.dropLast(45).last?.calls, 1) }
            let originalStart = span == .year ? period.calendar.first!.start : period.calendar.suffix(30).first!.start
            let requests = await fixture.requests
            XCTAssertEqual(requests.filter { $0.path == "/desktop/v1/usage" && $0.start == originalStart }.count, 1)
        }
    }

    func testFreshCalendarWithoutAnAggregateUsesVerifiedDayLogsAndMarksAnUnverifiedRefreshStale() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 1, hour: 1)])
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(initial.calendar.last?.calls, 1)
        clock.advance(by: 300)
        await fixture.replace(events: [.init(hour: 1), .init(hour: 2), .init(day: 1, hour: 1)])
        let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(today.calls, 2)
        XCTAssertEqual(today.calendar.last?.calls, 2)
        XCTAssertFalse(today.isStale)

        clock.advance(by: 300)
        let rolling = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(rolling.calls, 2)
        XCTAssertEqual(rolling.calendar.last?.calls, 2)
        XCTAssertTrue(rolling.isStale)
    }

    func testYesterdayOnlyRefreshCannotMarkAnOlderTodayCellFresh() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 1, hour: 1)])
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(initial.calendar.last?.calls, 1)
        clock.advance(by: 300)
        await fixture.replace(events: [.init(hour: 1), .init(hour: 2), .init(day: 1, hour: 1)])
        let yesterday = try await service.load(accountID: 123, pat: "synthetic-a", range: .yesterday, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(yesterday.calls, 1)
        XCTAssertEqual(yesterday.calendar.last?.calls, 1)
        XCTAssertTrue(yesterday.isStale)
        let today = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(today.calendar.last?.calls, 2)
        XCTAssertFalse(today.isStale)
    }

    func testUnknownYearCoverageStillReusesTheCalendarAttemptOnRangeSwitch() async throws {
        let fixture = UsageFixture(events: [], maxRange: 8)
        let service = usageService(fixture)
        let first = try await service.load(accountID: 123, pat: "synthetic-a", range: .last7Days, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(first.calendar.count, period.calendar.count)
        XCTAssertTrue(first.calendar.allSatisfy { $0.calls == nil })
        let second = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertTrue(second.calendar.allSatisfy { $0.calls == nil })
        let requests = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(requests.map(\.start), [period.calendar.first!.start, period.today.start - 86_400])
    }

    func testAccountMismatchInvalidatesDiskAccessForThatCredential() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        _ = try await usageService(fixture, directory: directory).load(accountID: 123, pat: "synthetic-a", range: .today,
                                                                      quotaPerUSD: 1, calendarSpan: .month)
        let mismatched = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/user/self" { return UsageFixture.json(["id": 124]) }
            return try await fixture.respond(request, limit: limit)
        })
        do {
            _ = try await mismatched.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
            XCTFail("A mismatched credential returned usage")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .accountMismatch) }
        await fixture.setProfileStatus(503)
        do {
            _ = try await usageService(fixture, directory: directory).load(accountID: 123, pat: "synthetic-a", range: .today,
                                                                          quotaPerUSD: 1, calendarSpan: .month)
            XCTFail("A known mismatched credential reopened saved usage during an outage")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .unavailable) }
    }

    func testConcurrentRollingSecondsCannotOverwriteTheNewerSnapshot() async throws {
        let clock = TestClock()
        let held = HeldUsageProfile()
        let fixture = UsageFixture(events: [
            .init(day: 1, hour: 15, second: 2_940), .init(hour: 15, second: 2_940),
            .init(hour: 15, second: 2_941)
        ], endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { clock.now() }, transport: { request, limit in
            if request.url?.path == "/api/user/self" { await held.holdFirst() }
            return try await fixture.respond(request, limit: limit)
        })
        defer { Task { await held.release() } }
        let first = Task {
            try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        }
        await held.waitUntilHeld()
        clock.advance()
        let second = Task {
            try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        }
        await fixture.waitUntilProfileRequested()
        await held.release()
        let older = try await first.value
        let newer = try await second.value
        XCTAssertEqual(older.intervalEnd, UsageFixture.now)
        XCTAssertEqual(newer.intervalEnd, UsageFixture.now.addingTimeInterval(1))
        let requests = await fixture.requests
        let heatmapStart = period.calendar.suffix(30).first!.start
        XCTAssertEqual(requests.filter { $0.path == "/desktop/v1/usage" && $0.start == heatmapStart }.count, 1)

        clock.advance()
        await fixture.setProfileStatus(503)
        let stale = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.intervalEnd, newer.intervalEnd)
    }

    func testPagedLogsMeasureBothClippedEdgesWithoutHourlyEndpoint() async throws {
        let events = (0..<101).map { index in
            UsageFixture.Event(hour: 14, second: index, quota: 2)
        } + [.init(day: 1, hour: 15, second: 2_940, quota: 11), .init(hour: 15, second: 2_939, quota: 13)]
        let fixture = UsageFixture(events: events)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if let path = request.url?.path, ["/api/data/self", "/api/log/self/export"].contains(path) {
                return UsageFixture.http(status: 404)
            }
            return try await fixture.respond(request, limit: limit)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                            quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertEqual(report.hourly.first?.cost, Decimal(11) / 2)
        XCTAssertEqual(report.hourly.last?.cost, Decimal(13) / 2)
        XCTAssertEqual(report.hourly.first { $0.start == period.today.start + 14 * 3_600 }?.cost, 101)
        XCTAssertEqual(report.hourly.compactMap(\.cost).reduce(0, +), report.cost)
        let pages = await fixture.requests.filter { $0.path == "/api/log/self" && $0.start == period.end - 86_400 }
        XCTAssertEqual(pages.map(\.page), [1, 2])
        XCTAssertTrue(pages.allSatisfy { $0.auth == "Bearer synthetic-a" && $0.end == period.end - 1 })
    }

    func testHourlyFallbackAddsRepeatedModelGroupsInTheSameHour() async throws {
        let hour = period.today.start + 14 * 3_600
        let fixture = UsageFixture(events: [.init(hour: 14, quota: 31)], footerAdjustment: 1)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/data/self" {
                let rows = [("old", "gpt", 12), ("current", "gpt", 15), ("current", "claude", 4)]
                return UsageFixture.json(rows.map { name, model, quota in
                    ["user_id": 123, "username": name, "model_name": model, "created_at": hour,
                     "count": 1, "token_used": 110, "quota": quota] as [String: Any]
                })
            }
            return try await fixture.respond(request, limit: limit)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                            quotaPerUSD: 2, calendarSpan: .month)
        XCTAssertEqual(report.cost, Decimal(31) / 2)
        XCTAssertEqual(report.costScope, .consumptionLogs)
        XCTAssertEqual(report.calls, 3)
        XCTAssertEqual(report.callsScope, .completeHours)
        XCTAssertEqual(report.cacheRate, 10)
        XCTAssertTrue(report.cacheIsSampled)
        XCTAssertEqual(report.models.first { $0.id == "gpt" }?.cost, Decimal(27) / 2)
        XCTAssertEqual(report.hourly.filter { $0.cost != nil }.map(\.start), [hour])
        XCTAssertEqual(report.hourly.first { $0.start == hour }?.cost, Decimal(31) / 2)
    }

    func testLegacyDayOnlyCacheCannotProduceHourlyCosts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true)
        let live = try await usageService(fixture, directory: directory).load(accountID: 123, pat: "synthetic-a", range: .today,
                                                                            quotaPerUSD: 1, calendarSpan: .month)
        let cache = directory.appendingPathComponent("123-today.json")
        let previous = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: cache))
        let legacy = UsageSnapshot(accountID: 123, updatedAt: previous.updatedAt, latestDay: previous.latestDay,
                                   daily: previous.daily, credentialDigest: previous.credentialDigest,
                                   shortSummary: previous.shortSummary, shortStart: previous.shortStart, shortEnd: previous.shortEnd)
        try JSONEncoder().encode(legacy).write(to: cache)
        await fixture.setProfileStatus(503)
        let stale = try await usageService(fixture, directory: directory).load(accountID: 123, pat: "synthetic-a", range: .today,
                                                                             quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.cost, live.cost)
        XCTAssertEqual(stale.hourly.map(\.start), live.hourly.map(\.start))
        XCTAssertTrue(stale.hourly.allSatisfy { $0.cost == nil })
        XCTAssertEqual(live.hourly.first { $0.start == period.today.start + 3_600 }?.cost, 170)
    }

    func testColdRollingCalendarUsesBatchedHoursAndOnlyExactRollingLogDetail() async throws {
        for periodic in [false, true] {
            let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 29, hour: 1)])
            let service = usageService(fixture)
            let report: UsageReport
            if periodic {
                report = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                         quotaPerUSD: 1, calendarSpan: .month)
            } else {
                report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                quotaPerUSD: 1, calendarSpan: .month)
            }
            XCTAssertEqual(report.calendar.first?.cost, 170)
            XCTAssertNil(report.calendar.dropLast().last?.cost)
            let requests = await fixture.requests
            let logs = requests.filter { $0.path.hasPrefix("/api/log/") }
            XCTAssertEqual(logs.map(\.start), [period.end - 86_400, period.end - 86_400])
            XCTAssertTrue(logs.allSatisfy { $0.end == period.end - 1 })
            let hours = requests.filter { $0.path == "/api/data/self" }
            XCTAssertEqual(hours.count, 2)
            XCTAssertEqual(hours.last?.start, period.calendar.suffix(30).first?.start)
            XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
        }
    }

    func testRecentTicksKeepTheSelectedYearAndRevalidateBothRecentDates() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 1, hour: 1), .init(day: 45, hour: 1)], endpointAvailable: true)
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                             quotaPerUSD: 1, calendarSpan: .year)
        await fixture.replace(events: [.init(hour: 2), .init(hour: 3), .init(day: 1, hour: 1), .init(day: 1, hour: 2)])
        for range: UsageRange in [.today, .yesterday, .last24Hours] {
            let previously = await fixture.requests.count
            clock.advance(by: 60)
            let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: range,
                                                       quotaPerUSD: 1, calendarSpan: .year)
            XCTAssertFalse(tick.isStale)
            XCTAssertEqual(tick.calendar.map(\.id), initial.calendar.map(\.id))
            XCTAssertEqual(tick.calendar.dropLast(45).last?.calls, 1)
            XCTAssertEqual(tick.calendar.suffix(2).map(\.calls), [2, 2])
            let requests = await Array(fixture.requests.dropFirst(previously))
            XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
            XCTAssertEqual(requests.filter { $0.path == "/desktop/v1/usage" }.map(\.start), [period.today.start - 86_400])
            XCTAssertTrue(requests.filter { $0.start > 0 }.allSatisfy { $0.start >= period.today.start - 86_400 })
            XCTAssertEqual(requests.filter { $0.path == "/api/data/self" }.count, 1)
        }
    }

    func testRecentMonthSummaryReplacesRecentTotalsAndKeepsTheClosedDates() async throws {
        let clock = TestClock()
        let recent: [UsageFixture.Event] = [.init(hour: 1, model: "recent", quota: 21), .init(day: 1, hour: 1, model: "recent", quota: 5)]
        let earlier: [UsageFixture.Event] = [.init(day: 15, hour: 1, model: "older", quota: 400), .init(day: 45, hour: 1, quota: 500)]
        let fixture = UsageFixture(events: recent + earlier, endpointAvailable: true)
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                             quotaPerUSD: 2, calendarSpan: .year)
        XCTAssertEqual(initial.cost, 213)
        await fixture.replace(events: earlier + [.init(hour: 2, model: "new", quota: 61)])
        for range: UsageRange in [.last30Days, .last7Days, .last30Days] {
            let previously = await fixture.requests.count
            clock.advance(by: 60)
            let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: range,
                                                       quotaPerUSD: 2, calendarSpan: .year)
            XCTAssertFalse(tick.isStale)
            XCTAssertEqual(tick.cost, Decimal(range == .last30Days ? 461 : 61) / 2)
            XCTAssertEqual(tick.calls, range == .last30Days ? 2 : 1)
            XCTAssertEqual(tick.models.map(\.id), range == .last30Days ? ["new", "older"] : ["new"])
            XCTAssertEqual(tick.cacheRate, 10)
            XCTAssertEqual(tick.calendar.dropLast(45).last?.cost, 250)
            XCTAssertEqual(tick.calendar.dropLast(15).last?.cost, 200)
            XCTAssertEqual(tick.calendar.suffix(2).map(\.calls), [0, 1])
            let requests = await Array(fixture.requests.dropFirst(previously))
            XCTAssertEqual(requests.map(\.path), ["/api/user/self", "/desktop/v1/usage"])
            XCTAssertEqual(requests.last?.start, period.calendar.suffix(7).first?.start)
            XCTAssertEqual(requests.last?.end, Int64(clock.now().timeIntervalSince1970))
        }
    }

    func testRecentColdYearReadsMonthOnceAndDenialStopsNativeFallback() async throws {
        let clock = TestClock()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 29, hour: 1), .init(day: 45, hour: 1)], endpointAvailable: true)
        let service = usageService(fixture, directory: directory, now: { clock.now() })
        let initial = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .today,
                                                       quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(initial.calendar.count, period.calendar.count)
        XCTAssertNil(initial.calendar.dropLast(45).last?.calls)
        XCTAssertEqual(initial.calendar.dropLast(29).last?.calls, 1)
        clock.advance(by: 60)
        let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .today,
                                                    quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(initial.calendar.map(\.calls), tick.calendar.map(\.calls))
        let starts = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }.map(\.start)
        XCTAssertEqual(starts, [period.calendar.suffix(30).first!.start, period.today.start - 86_400])
        let deniedFixture = UsageFixture(events: [], aggregateOverride: UsageFixture.http(status: 403))
        do {
            _ = try await usageService(deniedFixture, directory: directory, now: { clock.now() })
                .refreshRecent(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .year)
            XCTFail("Denied refresh must not show saved usage")
        } catch { XCTAssertEqual(error as? DesktopUsageError, .forbidden) }
        let deniedPaths = await deniedFixture.requests.map(\.path)
        XCTAssertEqual(deniedPaths, ["/api/user/self", "/desktop/v1/usage"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testMissingLogCostsStayUnknownWhenWholeDateEvidenceDisagrees() async throws {
        let fixture = UsageFixture(events: [.init(hour: 12, quota: 5), .init(hour: 15, second: 2_930, quota: 15)], endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            switch request.url?.path {
            case "/api/log/self/stat":
                return UsageFixture.json(["quota": 5])
            case "/api/log/self/export":
                return UsageFixture.export(events: [.init(hour: 12, quota: 5)], accountID: 123)
            default:
                return try await fixture.respond(request, limit: limit)
            }
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                            quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(report.hourly.first { $0.start == period.today.start + 12 * 3_600 }?.cost, 5)
        XCTAssertEqual(report.calendar.last?.cost, 20)
        XCTAssertTrue(report.summaryIsPartial)
        XCTAssertNil(report.hourly.last?.cost)
        XCTAssertNil(report.hourly.first?.cost)
    }

    func testRecentNativeReloadsTodayForYesterdayAndKeepsYearHistory() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 1, hour: 1), .init(day: 45, hour: 1)])
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                             quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(initial.calendar.dropLast(45).last?.calls, 1)
        let previously = await fixture.requests.count
        clock.advance(by: 60)
        await fixture.replace(events: [.init(hour: 1), .init(hour: 15, second: 2_970), .init(day: 1, hour: 1)])
        let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .yesterday,
                                                   quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertFalse(tick.isStale)
        XCTAssertEqual(tick.calls, 1)
        XCTAssertEqual(tick.calendar.suffix(2).map(\.calls), [1, 2])
        XCTAssertEqual(tick.calendar.dropLast(45).last?.calls, 1)
        let requests = await Array(fixture.requests.dropFirst(previously))
        XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
        XCTAssertEqual(requests.filter { $0.path == "/api/log/self/export" }.map(\.start), [period.today.start - 86_400, period.today.start])
        XCTAssertTrue(requests.filter { $0.start > 0 }.allSatisfy { $0.start >= period.today.start - 86_400 })
    }

    func testRecentMonthRefreshRebasesOnceAtShanghaiMidnight() async throws {
        let clock = TestClock()
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 29, hour: 1)])
        let service = usageService(fixture, now: { clock.now() })
        let initial = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                                       quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(initial.cost, 340)
        clock.advance(by: Double(period.today.start + 86_400 - period.end) + 15)
        await fixture.replace(events: [.init(day: -1, hour: 0, second: 5, quota: 80), .init(hour: 1), .init(day: 29, hour: 1)])
        let afterMidnight = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                                            quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(afterMidnight.cost, 250)
        XCTAssertEqual(afterMidnight.daily.last?.id, "2026-12-08")
        clock.advance(by: 60)
        let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                                    quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(tick.cost, afterMidnight.cost)
        let requests = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(requests.map(\.start), [period.today.start - 29 * 86_400, period.today.start - 28 * 86_400,
                                                period.today.start - 5 * 86_400])
        await fixture.setProfileStatus(503)
        let yesterday = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .yesterday,
                                                         quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(yesterday.isStale)
        XCTAssertNil(yesterday.cost)
        XCTAssertEqual(yesterday.hourly.count, 24)
        XCTAssertTrue(yesterday.hourly.allSatisfy { $0.cost == nil })
    }

    func testManualRollingRefreshStillReadsCalendarLogFallbackWhenDashboardIsMissing() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 29, hour: 1)])
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/data/self" { return UsageFixture.http(status: 404) }
            return try await fixture.respond(request, limit: limit)
        })
        let manual = try await service.refresh(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                               quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(manual.cost, 170)
        XCTAssertEqual(manual.calendar.first?.cost, 170)
        let exports = await fixture.requests.filter { $0.path == "/api/log/self/export" }
        XCTAssertEqual(exports.map(\.start), [period.end - 86_400, period.calendar.suffix(30).first!.start])
    }

    func testColdPeriodicMonthDoesNotStandInForExplicitYearLoad() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 1), .init(day: 45, hour: 1)], endpointAvailable: true)
        let service = usageService(fixture, directory: directory)
        let periodic = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                        quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(periodic.calendar.last?.calls, 1)
        XCTAssertNil(periodic.calendar.dropLast(45).last?.calls)
        let explicit = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                              quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(explicit.calendar.dropLast(45).last?.calls, 1)
        let requests = await fixture.requests.filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(requests.map(\.start), [period.calendar.suffix(30).first!.start, period.calendar.first!.start])
    }

    private func usageService(_ fixture: UsageFixture, directory: URL? = nil,
                              now: @escaping @Sendable () -> Date = { UsageFixture.now }) -> DesktopUsageService {
        DesktopUsageService(cacheDirectory: directory, now: now, transport: { try await fixture.respond($0, limit: $1) })
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = UsageFixture.now

    func now() -> Date { lock.withLock { stored } }
    func advance(by seconds: TimeInterval = 1) { lock.withLock { stored.addTimeInterval(seconds) } }
}

private actor HeldUsageProfile {
    private var first = true
    private var blocked: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []

    func holdFirst() async {
        guard first else { return }
        first = false
        await withCheckedContinuation { continuation in
            blocked = continuation
            for observer in observers { observer.resume() }
            observers.removeAll()
        }
    }

    func waitUntilHeld() async {
        if blocked != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

private actor UsageAggregateStarts {
    private(set) var values: [Int64] = []
    func record(_ value: Int64) { values.append(value) }
}
