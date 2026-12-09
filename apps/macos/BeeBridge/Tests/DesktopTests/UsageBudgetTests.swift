import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageBudgetTests: XCTestCase {
    func testHighVolumeNeedsBoundedNativePATAggregate() async throws {
        let models = ["gpt-5.4", "gpt-5.4-mini", "gpt-5.5", "claude-opus-4-7", "claude-sonnet-4-6",
                      "claude-haiku-4-5", "gemini-3.1-pro", "deepseek-v4-pro"]
        let events: [UsageFixture.Event] = (0..<30_000).map { index in
            let model = models[index % models.count]
            let other = model.hasPrefix("claude") ? UsageFixture.claudeMetadata : UsageFixture.gptMetadata
            return .init(day: index / 1_000, hour: (index % 1000) % (index < 1_000 ? 15 : 24),
                         second: index % 3600, model: model, quota: Int64(825 + index % 900),
                         prompt: Int64(16_384 + index % 816), completion: Int64(212 + index % 400), other: other)
        }
        let export = UsageFixture.export(events: events, accountID: 123)
        XCTAssertGreaterThan(export.data.count, 17 * 1024 * 1024)
        XCTAssertGreaterThan((events.count + 99) / 100, UsageHTTPBudget.maxRequests)
        for endpoint in [false, true] {
            let fixture = UsageFixture(events: events, endpointAvailable: endpoint)
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
                try await fixture.respond($0, limit: $1)
            })
            let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 500_000, includeCalendar: true)
            let requests = await fixture.requests
            XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
            let bytes = await fixture.consumedBytes
            XCTAssertLessThanOrEqual(bytes, UsageHTTPBudget.maxBytes)
            let aggregate = try XCTUnwrap(requests.first { $0.path == "/desktop/v1/usage" })
            XCTAssertEqual(aggregate.auth, "Bearer synthetic-a")
            XCTAssertLessThanOrEqual(aggregate.limit, 1_048_576)
            let aggregateBytes = await fixture.responseBytes(for: "/desktop/v1/usage")
            print("usage budget aggregate=\(endpoint) requests=\(requests.count) bodyBytes=\(bytes) aggregateBytes=\(aggregateBytes) nativeExportBytes=\(export.data.count)")
            if endpoint {
                XCTAssertFalse(requests.contains { $0.path == "/api/log/self/export" })
                XCTAssertEqual(report.calls, 30_000)
                XCTAssertEqual(report.models.count, models.count)
                XCTAssertEqual(report.models.compactMap(\.calls).reduce(0, +), report.calls)
                XCTAssertEqual(report.daily.compactMap(\.tokens).reduce(0, +), report.tokens)
                XCTAssertEqual(report.cacheRate, 10)
                XCTAssertEqual(report.calendar.first?.calls, 0)
            } else {
                XCTAssertNil(report.calls)
                XCTAssertNil(report.tokens)
                XCTAssertNil(report.cacheRate)
                XCTAssertNil(report.cost)
                XCTAssertTrue(report.summaryIsPartial)
                XCTAssertEqual(report.models.count, models.count)
                XCTAssertEqual(report.models.compactMap(\.calls).reduce(0, +), 30_000)
                XCTAssertEqual(report.daily.last?.calls, 1_000)
                XCTAssertNil(report.calendar.first?.calls)
                let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7,
                                                  quotaPerUSD: 500_000, includeCalendar: false)
                XCTAssertNil(week.calls)
                XCTAssertNil(week.cacheRate)
                XCTAssertTrue(week.summaryIsPartial)
                XCTAssertEqual(week.models.compactMap(\.calls).reduce(0, +), 7_000)
                XCTAssertEqual(week.daily.compactMap(\.calls).reduce(0, +), 7_000)
            }
        }
    }

    func testCalendarAndLargeMonthLeaveBudgetForRecentWeek() async throws {
        let older = (0..<4_500).map { index in
            UsageFixture.Event(day: 7 + index % 23, hour: 1, second: index / 23, model: "gpt", other: UsageFixture.gptMetadata)
        }
        let recent = (0..<420).map { index in
            UsageFixture.Event(day: index % 7, hour: 1, second: index, model: "gpt", other: #"{"cache_tokens":25}"#)
        }
        XCTAssertGreaterThan(UsageFixture.export(events: older + recent, accountID: 123).data.count, 2_359_296)
        let fixture = UsageFixture(events: older + recent, exportEnabled: false)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertEqual(report.calls, 420)
        XCTAssertEqual(report.cacheRate, 25)
        XCTAssertEqual(report.models.map(\.calls), [420])
        let requests = await fixture.requests
        XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
        let bytes = await fixture.consumedBytes
        XCTAssertLessThanOrEqual(bytes, UsageHTTPBudget.maxBytes)
    }

    func testSwitchToMonthFetchesDetailSkippedByWeekLoad() async throws {
        let events = (0..<450).map { index in
            UsageFixture.Event(day: index % 30, hour: 1, second: index / 30)
        }
        let fixture = UsageFixture(events: events, exportEnabled: false)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let week = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 1, includeCalendar: true)
        XCTAssertEqual(week.calls, 105)
        let month = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: 1, includeCalendar: true)
        XCTAssertEqual(month.calls, 450)
        XCTAssertEqual(month.cacheRate, 10)
        XCTAssertEqual(month.models.map(\.calls), [450])
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "/api/user/self" }.count, 2)
    }

    func testBoundedPaginationRequiresWholeCount() async throws {
        let events = (0..<240).map { index in UsageFixture.Event(day: index % 7, hour: 1, second: index) }
        let fixture = UsageFixture(events: events, exportEnabled: false)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: false)
        XCTAssertEqual(report.calls, 240)
        XCTAssertEqual(report.tokens, 26_400)
        XCTAssertEqual(report.cacheRate, 10)
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "/api/log/self" }.map(\.page), [1, 2, 3])
        XCTAssertFalse(requests.contains { $0.path == "/api/log/self/export" })
    }

    func testWrongCountDoesNotPublishNativeTotals() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1)], footerAdjustment: 1)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: false)
        XCTAssertNil(report.calls)
        XCTAssertNil(report.tokens)
        XCTAssertNil(report.cost)
        XCTAssertNil(report.cacheRate)
    }

    func testDuplicatedPaginationBoundaryLeavesOnlyIndependentHourlyObservations() async throws {
        let events = (0..<140).map { index in UsageFixture.Event(day: index < 100 ? index % 30 : 9, hour: 1, second: index) }
        let fixture = UsageFixture(events: events, exportEnabled: false, overlapPages: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 30, quotaPerUSD: nil, includeCalendar: false)
        XCTAssertNil(report.calls)
        XCTAssertNil(report.cacheRate)
        XCTAssertTrue(report.summaryIsPartial)
        XCTAssertEqual(report.daily.first?.calls, 3)
        XCTAssertEqual(report.models.map(\.calls), [140])
        // The subsequent narrower read is complete and can still show today.
        XCTAssertEqual(report.daily.last?.calls, 4)

        let unavailableDashboard = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/data/self" { return UsageFixture.http(status: 503) }
            return try await fixture.respond(request, limit: limit)
        })
        let withoutHourly = try await unavailableDashboard.load(accountID: 123, pat: "synthetic-a", days: 30,
                                                                 quotaPerUSD: nil, includeCalendar: false)
        XCTAssertNil(withoutHourly.calls)
        XCTAssertNil(withoutHourly.cacheRate)
        XCTAssertNil(withoutHourly.daily.first?.calls)
        XCTAssertEqual(withoutHourly.daily.last?.calls, 4)
        XCTAssertEqual(withoutHourly.models.map(\.calls), [28])
    }

    func testAggregateCoverageCanLeaveTodayUnknown() async throws {
        let fixture = UsageFixture(events: [.init(hour: 1)], endpointAvailable: true, aggregateUncoveredDays: 1)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", days: 7, quotaPerUSD: 500_000, includeCalendar: true)
        XCTAssertTrue(report.summaryIsPartial)
        XCTAssertEqual(report.calls, 0)
        XCTAssertNil(report.daily.last?.calls)
        XCTAssertEqual(report.daily.dropLast().last?.calls, 0)
        XCTAssertEqual(report.calendar.first?.calls, 0)
    }
}
