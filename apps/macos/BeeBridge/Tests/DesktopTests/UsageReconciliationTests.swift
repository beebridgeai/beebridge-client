import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageReconciliationTests: XCTestCase {
    private let period = UsagePeriod(now: UsageFixture.now)

    func testSparseRollingHoursKeepVerifiedYesterdayStaleUntilWholeDayRefresh() async throws {
        let clock = UsageReconciliationClock()
        let events: [UsageFixture.Event] = [
            .init(hour: 12, quota: 20), .init(day: 1, hour: 7, quota: 75), .init(day: 1, hour: 21, quota: 25)
        ]
        let fixture = UsageFixture(events: events)
        let yesterday = period.window(for: .yesterday).start
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport: UsageTransport = { request, limit in
            if request.url?.path == "/api/data/self", queryStart(request) == yesterday, clock.minute == 1 {
                return UsageFixture.json([events[0], events[2]].map { event in
                    ["user_id": 123, "username": "synthetic", "model_name": event.model, "created_at": event.timestamp,
                     "count": 1, "token_used": event.prompt + event.completion, "quota": event.quota]
                })
            }
            return try await fixture.respond(request, limit: limit)
        }
        let service = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        let verified = try await service.load(accountID: 123, pat: "synthetic-a", range: .yesterday, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(verified.cost, 100)
        XCTAssertEqual(verified.calendar.dropLast().last?.cost, 100)
        clock.advance()
        let requestCount = await fixture.requests.count
        let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(tick.daily.first?.cost, 25)
        XCTAssertEqual(tick.calendar.dropLast().last?.cost, 100)
        XCTAssertTrue(tick.isStale)
        XCTAssertEqual(tick.updatedAt, verified.updatedAt)
        let tickRequests = await fixture.requests.dropFirst(requestCount)
        XCTAssertTrue(tickRequests.filter { $0.start > 0 }.allSatisfy { $0.start >= yesterday })

        await fixture.setProfileStatus(503)
        let restarted = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        let cached = try await restarted.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(cached.calendar.dropLast().last?.cost, 100)
        XCTAssertTrue(cached.isStale)
        XCTAssertEqual(cached.updatedAt, verified.updatedAt)

        await fixture.setProfileStatus(200)
        await fixture.replace(events: [events[0], events[2]])
        clock.advance()
        let refreshed = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .yesterday,
                                                        quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(refreshed.calendar.dropLast().last?.cost, 25)
        XCTAssertFalse(refreshed.isStale)
    }

    func testPartialMonthReplacesRecentModelsAndKeepsHistoricalObservations() async throws {
        let clock = UsageReconciliationClock()
        let historical = UsageFixture.Event(day: 15, hour: 1, model: "older", quota: 50)
        let fixture = UsageFixture(events: [historical, .init(hour: 1, model: "current", quota: 20)])
        let monthStart = period.window(for: .last30Days).start
        let weekStart = period.window(for: .last7Days).start
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport: UsageTransport = { request, limit in
            let response = try await fixture.respond(request, limit: limit)
            if request.url?.path == "/api/log/self/export", queryStart(request) == monthStart {
                throw DesktopUsageError.overBudget
            }
            return response
        }
        let service = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(initial.models.map(\.id), ["current", "older"])
        XCTAssertNil(initial.cost)
        let requestCount = await fixture.requests.count
        let restarted = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        for (service, quota) in [(service, 21), (restarted, 22), (restarted, 23)] {
            clock.advance()
            await fixture.replace(events: [historical, .init(hour: 1, model: "older", quota: Int64(quota))])
            let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                                       quotaPerUSD: 1, calendarSpan: .month)
            XCTAssertEqual(tick.models.map(\.id), ["older"])
            XCTAssertEqual(tick.models.first?.cost, Decimal(50 + quota))
            XCTAssertEqual(tick.daily.dropLast(15).last?.cost, 50)
            XCTAssertNil(tick.cost)
            XCTAssertNil(tick.cacheRate)
            XCTAssertTrue(tick.summaryIsPartial)
        }
        let tickRequests = await fixture.requests.dropFirst(requestCount)
        XCTAssertEqual(tickRequests.filter { $0.path == "/desktop/v1/usage" }.map(\.start), Array(repeating: weekStart, count: 3))
        XCTAssertTrue(tickRequests.filter { $0.start > 0 }.allSatisfy { $0.start >= weekStart })
    }

    func testLegacyWeeklySnapshotRebuildsMonthHistoryOnce() async throws {
        let clock = UsageReconciliationClock()
        let fixture = UsageFixture(events: [.init(hour: 1, model: "current", quota: 20), .init(day: 15, hour: 1, model: "older", quota: 50)])
        let monthStart = period.window(for: .last30Days).start
        let weekStart = period.window(for: .last7Days).start
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport: UsageTransport = { request, limit in
            let response = try await fixture.respond(request, limit: limit)
            if request.url?.path == "/api/log/self/export", queryStart(request) == monthStart {
                throw DesktopUsageError.overBudget
            }
            return response
        }
        let service = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        _ = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        let calendarFile = directory.appendingPathComponent("123-calendar-month.json")
        var legacy = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: calendarFile))
        legacy.dailySpan = 7
        legacy.observedModels = [30: try XCTUnwrap(legacy.observedModels?[7])]
        try JSONEncoder().encode(legacy).write(to: directory.appendingPathComponent("123-last30Days.json"))
        legacy.queriedDays = 7
        legacy.dailySpan = 30
        legacy.observedModels = nil
        try JSONEncoder().encode(legacy).write(to: calendarFile)

        let restarted = DesktopUsageService(cacheDirectory: directory, now: clock.now, transport: transport)
        let requestCount = await fixture.requests.count
        for _ in 0..<2 {
            clock.advance()
            let tick = try await restarted.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days,
                                                         quotaPerUSD: 1, calendarSpan: .month)
            XCTAssertEqual(tick.models.map(\.id), ["current", "older"])
        }
        let periods = await fixture.requests.dropFirst(requestCount).filter { $0.path == "/desktop/v1/usage" }
        XCTAssertEqual(periods.map(\.start), [monthStart, weekStart])
    }

    func testMonthlyCacheUsesWeekMeasurementWhenAllHistoricalDaysAreKnownEmpty() async throws {
        let result = try await cacheRateAfterRefresh(olderEvents: [], initialWeekPair: nil, refreshedWeekPair: ("8", "20"))
        XCTAssertEqual(result.initial.cacheRate, 80)
        XCTAssertEqual(result.initial.daily.dropLast(7).map(\.calls), Array(repeating: 0, count: 23))
        XCTAssertEqual(result.tick.calls, 2)
        XCTAssertEqual(result.tick.cacheRate, 40)
    }

    func testMonthlyCacheStaysUnknownWhenEitherNonemptySliceLacksMeasurements() async throws {
        let old = UsageFixture.Event(day: 15, hour: 1, model: "older", quota: 50)
        let unknownHistory = try await cacheRateAfterRefresh(olderEvents: [old], initialWeekPair: nil, refreshedWeekPair: ("8", "20"))
        XCTAssertEqual(unknownHistory.tick.calls, 3)
        XCTAssertNil(unknownHistory.tick.cacheRate)
        for missing: (String, String)? in [nil, ("0", "0")] {
            let unknownWeek = try await cacheRateAfterRefresh(olderEvents: [old], initialWeekPair: ("4", "5"), refreshedWeekPair: missing)
            XCTAssertEqual(unknownWeek.tick.calls, 3)
            XCTAssertNil(unknownWeek.tick.cacheRate)
        }
    }

    private func cacheRateAfterRefresh(olderEvents: [UsageFixture.Event], initialWeekPair: (String, String)?,
                                       refreshedWeekPair: (String, String)?) async throws -> (initial: UsageReport, tick: UsageReport) {
        let clock = UsageReconciliationClock()
        let first = UsageFixture.Event(hour: 1, quota: 30, prompt: 10)
        let fixture = UsageFixture(events: olderEvents + [first], endpointAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: clock.now, transport: { request, limit in
            let response = try await fixture.respond(request, limit: limit)
            guard request.url?.path == "/desktop/v1/usage",
                  let envelope = try JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                  var data = envelope["data"] as? [String: Any], var summaries = data["summaries"] as? [[String: Any]] else { return response }
            for index in summaries.indices {
                let counts = switch (clock.minute, summaries[index]["days"] as? Int) {
                case (0, 30): ("8", "10")
                case (0, 7): initialWeekPair
                default: refreshedWeekPair
                }
                summaries[index]["cache_read_tokens"] = counts?.0
                summaries[index]["cache_input_tokens"] = counts?.1
            }
            data["summaries"] = summaries
            return UsageFixture.json(data)
        })
        let initial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        clock.advance()
        await fixture.replace(events: olderEvents + [first, .init(hour: 2, quota: 30, prompt: 10)])
        let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last30Days, quotaPerUSD: 1, calendarSpan: .month)
        return (initial, tick)
    }
}

private func queryStart(_ request: URLRequest) -> Int64? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?
        .first { $0.name == "start_timestamp" }?.value.flatMap(Int64.init)
}

private final class UsageReconciliationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed = 0

    var minute: Int { lock.withLock { elapsed } }
    @Sendable func now() -> Date { UsageFixture.now.addingTimeInterval(Double(minute) * 60) }
    func advance() { lock.withLock { elapsed += 1 } }
}
