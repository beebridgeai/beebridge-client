import Combine
import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class UsageInterfaceWorkflowTests: XCTestCase {
    func testFiltersScopeTheReportWhileTheCalendarAndOverviewKeepTheirOwnRanges() async throws {
        let account = try AccountFixture()
        let fixture = UsageFixture(events: [
            .init(hour: 10, model: "today"),
            .init(day: 1, hour: 16, model: "late-yesterday"),
            .init(day: 1, hour: 12, model: "early-yesterday"),
            .init(day: 6, hour: 10, model: "this-week"),
            .init(day: 25, hour: 10, model: "this-month"),
            .init(day: 180, hour: 10, model: "this-year"),
        ], endpointAvailable: true)
        let store = makeStore(account) { request, limit in
            try await fixture.respond(request, limit: limit)
        }
        XCTAssertEqual(store.usageRange, .last24Hours)
        XCTAssertEqual(store.usageCalendarSpan, .month)
        store.openPage(.usage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage != nil }

        let initial = try XCTUnwrap(store.usage)
        XCTAssertEqual(initial.calls, 2)
        XCTAssertEqual(Set(initial.models.map(\.id)), ["late-yesterday", "today"])
        XCTAssertEqual(initial.daily.map(\.id), ["2026-12-06", "2026-12-07"])
        store.showUsage(range: .last7Days)
        try await waitUntil { !store.busyUsage && store.usage != nil }
        let week = try XCTUnwrap(store.usage)
        XCTAssertEqual(week.daily.count, 7)
        XCTAssertEqual(week.calendar.count, 30)
        XCTAssertEqual(store.usageCalendar.count, 30)
        XCTAssertNil(store.overview)
        let end = Int64(UsageFixture.now.timeIntervalSince1970)
        let oldestMonthRequest = end - 30 * 86_400
        let defaultRequests = await fixture.requests
        XCTAssertTrue(defaultRequests.filter { $0.start > 0 }.allSatisfy { $0.start >= oldestMonthRequest })

        let selections: [(UsageRange, [String], Set<String>)] = [
            (.last24Hours, ["2026-12-06", "2026-12-07"], ["late-yesterday", "today"]),
            (.today, ["2026-12-07"], ["today"]),
            (.yesterday, ["2026-12-06"], ["late-yesterday", "early-yesterday"]),
            (.last30Days, week.calendar.map(\.id), ["early-yesterday", "late-yesterday", "today", "this-week", "this-month"]),
        ]
        for (range, expectedDates, expectedModels) in selections {
            store.showUsage(range: range)
            XCTAssertNil(store.usage)
            XCTAssertEqual(store.usageCalendar.map(\.id), week.calendar.map(\.id), range.rawValue)
            try await waitUntil { !store.busyUsage && store.usage != nil }
            let report = try XCTUnwrap(store.usage)
            XCTAssertEqual(report.daily.map(\.id), expectedDates, range.rawValue)
            XCTAssertEqual(report.calls, Int64(expectedModels.count), range.rawValue)
            XCTAssertEqual(report.tokens, Int64(expectedModels.count * 110), range.rawValue)
            XCTAssertEqual(report.daily.compactMap(\.calls).reduce(0, +), report.calls, range.rawValue)
            XCTAssertEqual(Set(report.models.map(\.id)), expectedModels, range.rawValue)
            XCTAssertEqual(report.calendar.map(\.id), week.calendar.map(\.id), range.rawValue)
        }

        store.showUsageCalendar(span: .year)
        XCTAssertTrue(store.usageCalendar.isEmpty)
        try await waitUntil { !store.busyUsage && store.usageCalendar.count > 30 }
        let year = try XCTUnwrap(store.usage)
        XCTAssertGreaterThan(year.calendar.count, 30)
        XCTAssertEqual(year.daily.count, 30)
        XCTAssertEqual(store.usageRange, .last30Days)
        XCTAssertFalse(year.models.contains { $0.id == "this-year" })
        let yearRequests = await fixture.requests
        XCTAssertTrue(yearRequests.contains { $0.start > 0 && $0.start < oldestMonthRequest })

        store.openPage(.home)
        try await waitUntil { store.overview != nil }
        XCTAssertEqual(store.overview?.daily.map(\.id), week.daily.map(\.id))
        XCTAssertEqual(store.overview?.calls, week.calls)
        XCTAssertEqual(store.overview?.calendar.count, 0)
        XCTAssertEqual(store.usage?.daily.count, 30)

        store.openPage(.usage)
        store.showUsageCalendar(span: .month)
        try await waitUntil { !store.busyUsage && store.usageCalendar.count == 30 }
        XCTAssertEqual(store.usageCalendar.map(\.id), week.calendar.map(\.id))
        XCTAssertEqual(store.usage?.daily.count, 30)
    }

    func testOverviewShowsSevenDaySpendWhenNativeDetailExceedsBudget() async throws {
        let account = try AccountFixture()
        let highVolume = (0..<2_000).map { index in
            UsageFixture.Event(day: 3, hour: 9, second: index, quota: 250)
        }
        let fixture = UsageFixture(events: highVolume + [
            .init(hour: 10, quota: 2_230_000),
            .init(day: 6, hour: 0, quota: 750_000),
            .init(day: 7, hour: 23, second: 3_599, quota: 5_000_000),
            .init(hour: 15, second: 2_941, quota: 5_000_000),
        ], exportEnabled: false, aggregateOverride: UsageFixture.newAPIShell)
        let store = makeStore(account) { try await fixture.respond($0, limit: $1) }
        store.connect()
        try await waitUntil { store.overview != nil }

        let overview = try XCTUnwrap(store.overview)
        XCTAssertEqual(formatUSD(overview.cost), "$6.96")
        XCTAssertEqual(formatUSD(overview.daily.last?.cost), "$4.46")
        XCTAssertEqual(overview.daily.map(\.id), ["2026-12-01", "2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07"])
        XCTAssertEqual(overview.daily[0].cost, Decimal(string: "1.50"))
        XCTAssertNil(overview.daily[1].cost)
        XCTAssertNil(overview.calls)
        XCTAssertNil(overview.tokens)
        XCTAssertNil(overview.cacheRate)
        XCTAssertEqual(store.usageRange, .last24Hours)
        XCTAssertNil(store.usage)

        let requests = await fixture.requests
        let period = UsagePeriod(now: UsageFixture.now)
        let week = period.window(for: .last7Days)
        let totalRequest = try XCTUnwrap(requests.first { $0.path == "/api/log/self/stat" && $0.start == week.start })
        XCTAssertEqual(totalRequest.end, week.end)
        XCTAssertTrue(totalRequest.consume)
        XCTAssertFalse(requests.contains { $0.path == "/api/log/self" })
        XCTAssertFalse(requests.contains { $0.path == "/api/log/self/export" })

        await fixture.replace(events: [.init(hour: 10, quota: 2_230_000), .init(day: 6, hour: 0, quota: 750_000)])
        store.openPage(.usage)
        store.showUsage(range: .last7Days)
        try await waitUntil { store.usage?.calls == 2 }
        XCTAssertEqual(store.usage?.tokens, 220)
        XCTAssertEqual(store.usage?.cacheRate, 10)
        XCTAssertEqual(formatUSD(store.usage?.cost), "$5.96")
        let usageReads = await fixture.requests.dropFirst(requests.count)
        XCTAssertTrue(usageReads.contains { $0.path == "/api/log/self" })
    }

    func testOverviewUsesOnlyPositiveRecordedSpendWhenItsStatIsUnavailableOrInconsistent() async throws {
        let partialDays: [UsageFixture.Event] = [.init(day: 4, hour: 10, quota: 750_000), .init(hour: 10, quota: 2_230_000)]
        let allDays = (0..<7).map { UsageFixture.Event(day: $0, hour: 10, quota: 500_000) }
        let refused = UsageFixture.http(status: 403)
        let zero = UsageFixture.json(["quota": 0])
        let scenarios: [(stat: UsageHTTPResponse, events: [UsageFixture.Event], cost: String, note: String?)] = [
            (refused, partialDays, "$5.96", "已记录小计"),
            (zero, allDays, "$7.00", "已记录小计"),
            (refused, [.init(hour: 10, quota: 0)], "—", nil),
            (refused, [], "—", nil),
            (zero, [], "$0.00", "窗口内消费日志"),
        ]
        for sample in scenarios {
            let account = try AccountFixture()
            let fixture = UsageFixture(events: sample.events, exportEnabled: false)
            let store = makeStore(account) { request, limit in
                if request.url?.path == "/api/log/self/stat" { return sample.stat }
                if request.url?.path == "/api/log/self" { return UsageFixture.http(status: 503) }
                return try await fixture.respond(request, limit: limit)
            }
            store.connect()
            try await waitUntil { store.overview != nil || store.usageMessage != nil }
            XCTAssertEqual(formatUSD(store.overview?.cost), sample.cost)
            XCTAssertEqual(store.overview?.overviewSpendNote, sample.note)
            XCTAssertEqual(store.overview?.daily.compactMap(\.cost).count, sample.events.count)
            XCTAssertNil(store.usage)
        }
    }

    func testOverviewRefreshReplacesLegacyWeeklyCacheWithTheIndependentLogSum() async throws {
        let account = try AccountFixture()
        let directory = account.directory.appendingPathComponent("Usage-v1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let period = UsagePeriod(now: UsageFixture.now)
        let week = period.window(for: .last7Days)
        let events = (0..<7).map { offset in
            UsageFixture.Event(day: offset, hour: 1, quota: offset == 0 ? 2_230_000 : 250_000)
        } + (0..<2_000).map { UsageFixture.Event(day: 3, hour: 9, second: $0, quota: 0) }
        var cached = UsageSnapshot(accountID: 123, updatedAt: period.date.addingTimeInterval(-90), latestDay: period.today.id,
                                   queriedDays: 7, dailySpan: 7)
        cached.credentialDigest = SHA256.hash(data: Data(account.token.pat.utf8)).map { String(format: "%02x", $0) }.joined()
        for event in events {
            let day = try XCTUnwrap(week.day(at: event.timestamp))
            try cached.daily[day, default: UsageTotals()].add(event.totals)
        }
        cached.observedModels = [7: ["gpt": try UsageTotals.sum(cached.daily.values)]]
        let cache = directory.appendingPathComponent("123-recent.json")
        try JSONEncoder().encode(cached).write(to: cache)
        let fixture = UsageFixture(events: events, exportEnabled: false, aggregateOverride: UsageFixture.newAPIShell)
        let lateLog = UsageFixture.Event(day: 3, hour: 13, quota: 500_000)
        let fullLogs = UsageFixture(events: events + [lateLog])
        let store = makeStore(account, cacheDirectory: directory) { request, limit in
            if request.url?.path == "/api/log/self/stat" { return try await fullLogs.respond(request, limit: limit) }
            return try await fixture.respond(request, limit: limit)
        }

        await fixture.setProfileStatus(503)
        store.connect()
        try await waitUntil { store.overview?.isStale == true }
        XCTAssertEqual(store.overview?.daily.count, 7)
        XCTAssertEqual(formatUSD(store.overview?.daily.last?.cost), "$4.46")
        XCTAssertEqual(formatUSD(store.overview?.cost), "$7.46")
        XCTAssertEqual(store.overview?.overviewSpendNote, "已记录小计")
        let readsBeforeReopening = await fixture.requests.count
        let repeatedReport = expectation(description: "An immediate return to the overview started another read")
        repeatedReport.isInverted = true
        let observer = store.$overview.dropFirst().sink { _ in repeatedReport.fulfill() }
        store.openPage(.history)
        store.openPage(.home)
        await fulfillment(of: [repeatedReport], timeout: 0.15)
        observer.cancel()
        let readsAfterReopening = await fixture.requests.count
        XCTAssertEqual(readsAfterReopening, readsBeforeReopening)

        await fixture.setProfileStatus(200)
        store.refresh()
        try await waitUntil { store.overview?.isStale == false }
        XCTAssertEqual(formatUSD(store.overview?.cost), "$8.46")
        XCTAssertEqual(store.overview?.daily.compactMap(\.cost).reduce(0, +), Decimal(string: "7.46"))
        XCTAssertEqual(store.overview?.costScope, .consumptionLogs)
        XCTAssertNil(store.overview?.calls)
        let updated = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: directory.appendingPathComponent("123-overview.json")))
        XCTAssertEqual(updated.overviewReport(for: period, ratio: 500_000, stale: true).cost,
                       Decimal(string: "8.46"))

        let restarted = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }) { request, limit in
            if request.url?.path == "/api/log/self/stat" { return UsageFixture.http(status: 503) }
            return try await fixture.respond(request, limit: limit)
        }
        for _ in 0..<2 {
            let offlineStat = try await restarted.overview(accountID: 123, pat: account.token.pat, quotaPerUSD: 500_000, force: true)
            XCTAssertTrue(offlineStat.isStale)
            XCTAssertEqual(offlineStat.cost, Decimal(string: "8.46"))
        }
        let rotated = try await restarted.overview(accountID: 123, pat: "synthetic-new-authorization", quotaPerUSD: 500_000, force: false)
        XCTAssertEqual(formatUSD(rotated.cost), "$7.46")
        XCTAssertEqual(rotated.overviewSpendNote, "已记录小计")
        XCTAssertFalse(rotated.isStale)
    }

    func testSupersededRefreshAndAuthorizationCannotPublishOldUsage() async throws {
        let account = try AccountFixture()
        let fixture = UsageFixture(events: [.init(hour: 10), .init(day: 1, hour: 16)], endpointAvailable: true)
        let gate = UsageProfileGate()
        let store = makeStore(account) { request, limit in
            if request.url?.path == "/api/user/self", let status = await gate.waitIfArmed() {
                return UsageFixture.http(status: status)
            }
            return try await fixture.respond(request, limit: limit)
        }
        store.openPage(.usage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage != nil }
        let unexpectedReconnect = expectation(description: "A superseded request changed the current authorization")
        unexpectedReconnect.isInverted = true
        let observer = store.$needsReconnect.dropFirst().sink { if $0 { unexpectedReconnect.fulfill() } }
        defer { observer.cancel() }

        await gate.arm()
        store.refresh()
        do {
            try await waitUntil { await gate.isHolding }
            store.showUsage(range: .today)
            try await waitUntil { !store.busyUsage && store.usage != nil }
        } catch {
            await gate.release(status: 401)
            throw error
        }
        await gate.release(status: 401)

        await gate.arm()
        store.showUsageCalendar(span: .year)
        do {
            try await waitUntil { await gate.isHolding }
            XCTAssertEqual(store.usage?.daily.map(\.id), ["2026-12-07"])
            XCTAssertFalse(store.needsReconnect)
            XCTAssertTrue(store.usageCalendar.isEmpty)
            store.disconnect()
            XCTAssertNil(store.usage)
            XCTAssertTrue(store.usageCalendar.isEmpty)
            XCTAssertEqual(store.usageCalendarSpan, .month)
            store.connect()
            try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage != nil }
        } catch {
            await gate.release(status: 401)
            throw error
        }
        await gate.release(status: 401)
        await fulfillment(of: [unexpectedReconnect], timeout: 0.15)
        XCTAssertEqual(store.usageRange, .today)
        XCTAssertEqual(store.usage?.daily.map(\.id), ["2026-12-07"])
        XCTAssertEqual(store.usage?.calendar.count, 30)
        XCTAssertEqual(store.usageCalendar.count, 30)
        XCTAssertFalse(store.needsReconnect)
    }

    func testAutoRefreshReadsCurrentRangeOnceAndStopsOutsideUsage() async throws {
        let account = try AccountFixture()
        let fixture = UsageFixture(events: [.init(hour: 10), .init(day: 1, hour: 16)], endpointAvailable: true)
        let store = makeStore(account) { request, limit in
            try await fixture.respond(request, limit: limit)
        }
        store.openPage(.usage)
        store.autoRefreshUsage()
        XCTAssertFalse(store.busyUsage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage?.calls == 2 }
        store.showUsageCalendar(span: .year)
        try await waitUntil { !store.busyUsage && store.usageCalendar.count > 30 }
        store.showUsage(range: .today)
        try await waitUntil { !store.busyUsage && store.usage?.calls == 1 }
        let before = await fixture.requests.count
        await fixture.replace(events: [.init(hour: 10), .init(hour: 11), .init(day: 1, hour: 16)])
        await fixture.holdProfile()
        store.autoRefreshUsage()
        do {
            try await waitUntil { await fixture.requests.count > before }
            store.autoRefreshUsage()
            store.autoRefreshUsage()
            XCTAssertTrue(store.busyUsage)
        } catch {
            await fixture.releaseProfile()
            throw error
        }
        await fixture.releaseProfile()
        try await waitUntil { !store.busyUsage && store.usage?.calls == 2 }
        let reads = await Array(fixture.requests.dropFirst(before))
        XCTAssertEqual(reads.filter { $0.path == "/api/user/self" }.count, 1)
        let end = Int64(UsageFixture.now.timeIntervalSince1970)
        XCTAssertTrue(reads.filter { $0.start > 0 }.allSatisfy { $0.start >= end - 8 * 86_400 })
        XCTAssertEqual(store.usageRange, .today)
        XCTAssertEqual(store.usageCalendarSpan, .year)
        XCTAssertGreaterThan(store.usageCalendar.count, 30)
        store.openPage(.history)
        store.autoRefreshUsage()
        XCTAssertFalse(store.busyUsage)
        store.disconnect()
        store.openPage(.usage)
        store.autoRefreshUsage()
        XCTAssertFalse(store.busyUsage)
    }

    func testDeniedUsagePausesTicksUntilManualRetrySucceeds() async throws {
        let account = try AccountFixture()
        let fixture = UsageFixture(events: [.init(hour: 10)], endpointAvailable: true)
        await fixture.setProfileStatus(403)
        let store = makeStore(account) { try await fixture.respond($0, limit: $1) }
        store.openPage(.usage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usageMessage == DesktopUsageError.forbidden.localizedDescription }
        XCTAssertFalse(store.needsReconnect)
        let denied = await fixture.requests.count
        await fixture.setProfileStatus(200)
        store.autoRefreshUsage()
        try await waitUntil { !store.busyUsage }
        let afterTick = await fixture.requests.count
        XCTAssertEqual(afterTick, denied)
        XCTAssertNil(store.usage)

        store.refresh()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage?.calls == 1 }
        await fixture.replace(events: [.init(hour: 10), .init(hour: 11)])
        store.autoRefreshUsage()
        try await waitUntil { !store.busyUsage && store.usage?.calls == 2 }
    }

    func testLateProfileSuccessCannotReactivateARejectedUsageCredential() async throws {
        let account = try AccountFixture()
        let fixture = UsageFixture(events: [.init(hour: 10)], endpointAvailable: true)
        let store = makeStore(account) { try await fixture.respond($0, limit: $1) }
        store.openPage(.usage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage?.calls == 1 }
        let gate = UsageProfileGate()
        await gate.arm()
        account.reply = { [unowned account] request in
            if request.url?.path == "/api/user/self" {
                _ = await gate.waitIfArmed()
                return account.profile(id: 123, quota: 1000)
            }
            return try account.defaultReply(request)
        }
        await fixture.setProfileStatus(401)
        store.refresh()
        do {
            try await waitUntil { await gate.isHolding }
            try await waitUntil { store.needsReconnect && store.usage == nil }
        } catch {
            await gate.release(status: 200)
            throw error
        }
        await gate.release(status: 200)
        try await waitUntil { !store.busyAccount }
        let requests = await fixture.requests.count
        XCTAssertTrue(store.needsReconnect)
        store.autoRefreshUsage()
        try await waitUntil { !store.busyUsage }
        let after = await fixture.requests.count
        XCTAssertEqual(after, requests)
        await fixture.setProfileStatus(200)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage?.calls == 1 }
        XCTAssertFalse(store.needsReconnect)
    }

    func testExpiredUsageAuthorizationStopsBeforeRequestAndClearsShownData() async throws {
        let account = try AccountFixture()
        account.token = .init(pat: account.token.pat, expiresAt: Date().addingTimeInterval(2))
        let fixture = UsageFixture(events: [.init(hour: 10)], endpointAvailable: true)
        let store = makeStore(account) { try await fixture.respond($0, limit: $1) }
        store.openPage(.usage)
        store.connect()
        try await waitUntil { !store.busyAccount && !store.busyUsage && store.usage?.calls == 1 }
        let before = await fixture.requests.count
        await fixture.setProfileStatus(503)
        try await Task.sleep(for: .seconds(max(0, account.token.expiresAt.timeIntervalSinceNow) + 0.05))
        store.autoRefreshUsage()
        try await waitUntil { !store.busyUsage }
        let after = await fixture.requests.count
        XCTAssertEqual(after, before)
        XCTAssertNil(store.usage)
        XCTAssertTrue(store.usageCalendar.isEmpty)
        XCTAssertTrue(store.needsReconnect)
    }

    private func makeStore(_ account: AccountFixture, cacheDirectory: URL? = nil,
                           transport: @escaping UsageTransport) -> DesktopStore {
        account.reply = { [unowned account] request in
            if request.url?.path == "/api/user/self" { return account.profile(id: 123, quota: 1000) }
            return try account.defaultReply(request)
        }
        let stats = DesktopUsageService(cacheDirectory: cacheDirectory, now: { UsageFixture.now }, transport: transport)
        return DesktopStore(accounts: account.service, routes: DesktopRouteService(), installer: DesktopInstaller(),
                            stats: stats, recordsURL: account.directory.appendingPathComponent("state.json"))
    }

    private func waitUntil(_ predicate: @MainActor () async -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await predicate() else {
            XCTFail("The expected usage state was not reached.", file: file, line: line)
            throw URLError(.timedOut)
        }
    }
}

private actor UsageProfileGate {
    private var armed = false
    private var response: CheckedContinuation<Int, Never>?
    var isHolding: Bool { response != nil }

    func arm() { armed = true }

    func waitIfArmed() async -> Int? {
        guard armed else { return nil }
        armed = false
        return await withCheckedContinuation { response = $0 }
    }

    func release(status: Int) {
        armed = false
        response?.resume(returning: status)
        response = nil
    }
}
