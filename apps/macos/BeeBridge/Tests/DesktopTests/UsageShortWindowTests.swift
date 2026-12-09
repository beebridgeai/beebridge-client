import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class UsageShortWindowTests: XCTestCase {
    private let period = UsagePeriod(now: UsageFixture.now)

    func testExactIntervalAcceptsMaximumEscapedModelNames() async throws {
        let events = (0..<256).map { index in
            UsageFixture.Event(hour: 10, model: String(format: "%03d", index) + String(repeating: "<", count: 252))
        }
        let fixture = UsageFixture(events: events, endpointAvailable: true, exactWindowAvailable: true)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }) { request, limit in
            let isExact = request.url?.query?.contains("view=interval") == true
            var response = try await fixture.respond(request, limit: limit)
            if isExact {
                // The shared Go JSON encoder escapes HTML characters in valid model names.
                let encoded = String(decoding: response.data, as: UTF8.self)
                    .replacingOccurrences(of: "<", with: #"\u003c"#)
                let data = Data(encoded.utf8)
                guard data.count <= limit else { throw DesktopUsageError.overBudget }
                response = UsageHTTPResponse(status: response.status, mediaType: response.mediaType, data: data)
            }
            return response
        }
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                            quotaPerUSD: 500_000, calendarSpan: .month)
        XCTAssertEqual(report.models.count, 256)
        XCTAssertEqual(report.tokensScope, .window)
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.path), ["/api/user/self", "/desktop/v1/usage", "/desktop/v1/usage"])
    }

    func testUndeployedRouteShowsTheScreenshotScaleWithoutReadingThousandsOfLogs() async throws {
        let events: [UsageFixture.Event] = (0..<3_414).map { index in
            .init(day: index < 1_700 ? 1 : 0, hour: index < 1_700 ? 20 : 14, second: index % 1_700,
                  model: index < 1_700 ? "yesterday" : "today", quota: 50, prompt: 205_000, completion: 25, other: "{}")
        }
        let fixture = UsageFixture(events: events, aggregateOverride: UsageFixture.newAPIShell)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/log/self/export" { return UsageFixture.http(status: 422) }
            return try await fixture.respond(request, limit: limit)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                            quotaPerUSD: 1_000, calendarSpan: .month)
        XCTAssertEqual(report.cost, Decimal(string: "170.7"))
        XCTAssertEqual(report.calls, 3_414)
        XCTAssertEqual(report.tokens, 699_955_350)
        XCTAssertEqual(report.costScope, .consumptionLogs)
        XCTAssertEqual(report.callsScope, .consumptionLogs)
        XCTAssertEqual(report.tokensScope, .completeHours)
        XCTAssertEqual(report.modelScope, .completeHours)
        XCTAssertEqual(formatTokens(report.tokens), "699.96M")
        XCTAssertNil(report.cacheRate)
        XCTAssertEqual(report.models.map(\.id), ["today", "yesterday"])
        XCTAssertNil(report.hourly.first?.cost)
        XCTAssertNil(report.hourly.last?.cost)
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "/desktop/v1/usage" }.map(\.view), [nil])
        XCTAssertEqual(requests.filter { $0.path == "/api/log/self" }.map(\.page), [1])
        XCTAssertEqual(requests.filter { $0.path == "/api/log/self/stat" }.map(\.start), [period.end - 86_400])
        XCTAssertLessThanOrEqual(requests.count + 1, UsageHTTPBudget.maxRequests)
    }

    func testExactRouteClipsBothEdgesAndReusesTheSelectedCalendarOnTicks() async throws {
        let events: [UsageFixture.Event] = [
            .init(day: 1, hour: 15, second: 2_939, model: "outside"),
            .init(day: 1, hour: 15, second: 2_940, model: "start", quota: 2),
            .init(hour: 15, second: 2_939, model: "end", quota: 9),
            .init(hour: 15, second: 2_940, model: "after"),
            .init(day: 29, hour: 1, model: "calendar")
        ]
        let fixture = UsageFixture(events: events, endpointAvailable: true, exactWindowAvailable: true)
        let clock = ShortUsageClock()
        let service = DesktopUsageService(cacheDirectory: nil, now: { clock.now() }, transport: { try await fixture.respond($0, limit: $1) })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                            quotaPerUSD: 1, calendarSpan: .year)
        XCTAssertEqual(report.calls, 2)
        XCTAssertEqual(report.cost, 11)
        XCTAssertEqual(report.tokens, 220)
        XCTAssertEqual(report.cacheRate, 0)
        XCTAssertEqual(report.tokensScope, .window)
        XCTAssertEqual(Set(report.models.map(\.id)), ["start", "end"])
        XCTAssertEqual(report.daily.map(\.calls), [1, 1])
        XCTAssertEqual(report.calendar.suffix(2).map(\.calls), [2, 2])
        XCTAssertEqual(report.hourly.count, 25)
        XCTAssertEqual(report.hourly.first?.start, period.end - 86_400)
        XCTAssertEqual(report.hourly.first?.cost, 2)
        XCTAssertEqual(report.hourly.last?.end, period.end)
        XCTAssertEqual(report.hourly.last?.tokens, 110)
        XCTAssertEqual(report.hourly.last?.cost, 9)
        XCTAssertEqual(report.hourly[1].cost, 0)
        XCTAssertEqual(report.hourly.compactMap(\.cost).reduce(0, +), report.cost)
        let initial = await fixture.requests
        XCTAssertEqual(initial.map(\.path), ["/api/user/self", "/desktop/v1/usage", "/desktop/v1/usage"])
        XCTAssertNil(initial[1].view)
        XCTAssertEqual(initial[2].view, "interval")
        XCTAssertEqual(initial[2].end - initial[2].start + 1, 86_400)
        for _ in 0..<2 {
            let before = await fixture.requests.count
            clock.advance()
            let tick = try await service.refreshRecent(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                       quotaPerUSD: 1, calendarSpan: .year)
            XCTAssertEqual(tick.calendar.dropLast(29).last?.calls, 1)
            let reads = await Array(fixture.requests.dropFirst(before))
            XCTAssertEqual(reads.map(\.path), initial.map(\.path))
            XCTAssertEqual(reads[1].start, period.today.start - 86_400)
            XCTAssertLessThanOrEqual(reads[1].end - reads[1].start, 2 * 86_400)
            XCTAssertEqual(reads[2].end - reads[2].start + 1, 86_400)
        }
    }

    func testExactPartialAndNullDistinguishUnknownFromMeasuredZeroAndReplaceDisk() async throws {
        let fixture = UsageFixture(events: [.init(hour: 14, quota: 0, prompt: 0, completion: 0)],
                                   endpointAvailable: true, exactWindowAvailable: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let partial = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                             quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(partial.calls, 1)
        XCTAssertEqual(partial.tokens, 0)
        XCTAssertEqual(partial.cost, 0)
        XCTAssertEqual(partial.costScope, .observed)
        XCTAssertEqual(partial.cacheRate, 0)
        XCTAssertEqual(partial.daily.map(\.calls), [nil, 1])
        XCTAssertNil(partial.hourly.first?.cost)
        XCTAssertEqual(partial.hourly.last?.cost, 0)
        await fixture.replace(events: [])
        let empty = try await service.refresh(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                              quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertNil(empty.calls)
        XCTAssertNil(empty.cost)
        XCTAssertNil(empty.cacheRate)
        XCTAssertTrue(empty.hourly.allSatisfy { $0.cost == nil })
        XCTAssertFalse(empty.isStale)
        await fixture.setProfileStatus(503)
        let restarted = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let cached = try await restarted.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                              quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(cached.isStale)
        XCTAssertNil(cached.calls)
    }

    func testCalendarLimitProbesOnlyWhenTheHeaderAdvertisesSupport() async throws {
        for supportsExactWindow in [false, true] {
            let fixture = UsageFixture(events: [.init(hour: 15, second: 1)], exactWindowAvailable: true)
            let seen = ShortUsageRequests()
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
                let isInterval = await seen.record(request)
                if request.url?.path == "/desktop/v1/usage", !isInterval {
                    return UsageHTTPResponse(status: 422, mediaType: "application/json",
                                             data: Data(#"{"success":false,"code":"DESKTOP_USAGE_LIMIT"}"#.utf8),
                                             supportsExactWindow: supportsExactWindow)
                }
                return try await fixture.respond(request, limit: limit)
            })
            let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                                quotaPerUSD: 1, calendarSpan: .month)
            XCTAssertEqual(report.calls, 1)
            let requests = await seen.paths
            XCTAssertEqual(requests.filter { $0 == "interval" }.count, supportsExactWindow ? 1 : 0)
            XCTAssertEqual(requests.filter { $0 == "/desktop/v1/usage" }.count, 2)
            XCTAssertEqual(requests.contains("/api/log/self/stat"), !supportsExactWindow)
            XCTAssertLessThanOrEqual(requests.count, UsageHTTPBudget.maxRequests)
        }
    }

    func testExactLimitFallsBackButPermissionErrorsStopAllFurtherReadsAndPurgeCache() async throws {
        for status in [422, 401, 403] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let fixture = UsageFixture(events: [.init(hour: 14)], endpointAvailable: true, exactWindowAvailable: true)
            let initial = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: {
                try await fixture.respond($0, limit: $1)
            })
            _ = try await initial.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
            let seen = ShortUsageRequests()
            let service = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: { request, limit in
                if await seen.record(request) { return UsageFixture.http(status: status) }
                return try await fixture.respond(request, limit: limit)
            })
            if status == 422 {
                let report = try await service.refresh(accountID: 123, pat: "synthetic-a", range: .today,
                                                       quotaPerUSD: 1, calendarSpan: .month)
                XCTAssertEqual(report.calls, 1)
                XCTAssertEqual(report.cost, 170)
                let requests = await seen.paths
                XCTAssertTrue(requests.contains("/api/log/self/stat"))
                XCTAssertEqual(requests.filter { $0 == "interval" }.count, 1)
            } else {
                do {
                    _ = try await service.refresh(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
                    XCTFail("Usage cannot be returned after authorization failed")
                } catch { XCTAssertEqual(error as? DesktopUsageError, status == 401 ? .unauthorized : .forbidden) }
                let requests = await seen.paths
                XCTAssertEqual(requests, ["/api/user/self", "/desktop/v1/usage", "interval"])
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
            }
        }
    }

    func testInvalidExactDetailsCannotBeUsedButAnIncompleteCachePairLeavesOtherMetricsAvailable() async throws {
        for corruption in ["account", "timezone", "bounds", "sum", "hour", "model", "missing", "cache-null", "cache-type", "cache-order"] {
            let fixture = UsageFixture(events: [.init(hour: 14)], endpointAvailable: true, exactWindowAvailable: true)
            let seen = ShortUsageRequests()
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
                let exact = await seen.record(request)
                let response = try await fixture.respond(request, limit: limit)
                guard exact, let envelope = try JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                      var data = envelope["data"] as? [String: Any], var interval = data["interval"] as? [String: Any] else { return response }
                switch corruption {
                case "account": data["account_id"] = 124
                case "timezone": data["timezone"] = "UTC"
                case "bounds": data["end_timestamp"] = 1
                case "sum": interval["metrics"] = ["calls": 2, "tokens": 111, "quota": 1]
                case "hour": interval["hours"] = [["start_timestamp": 1, "metrics": ["calls": 1, "tokens": 110, "quota": 170]]]
                case "model":
                    let models = (interval["models"] as? [[String: Any]]) ?? []
                    interval["models"] = models + models
                case "cache-null": interval["cache_input_tokens"] = NSNull()
                case "cache-type": interval["cache_input_tokens"] = 100
                case "cache-order": interval["cache_read_tokens"] = "101"
                default: break
                }
                data["interval"] = corruption == "missing" ? nil : interval
                return UsageFixture.json(data)
            })
            if corruption.hasPrefix("cache-") {
                let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                                    quotaPerUSD: 1, calendarSpan: .month)
                XCTAssertEqual(report.calls, 1)
                XCTAssertEqual(report.cost, 170)
                XCTAssertNil(report.cacheRate)
            } else {
                do {
                    _ = try await service.load(accountID: 123, pat: "synthetic-a", range: .today, quotaPerUSD: 1, calendarSpan: .month)
                    XCTFail("An inconsistent interval cannot provide totals")
                } catch { XCTAssertEqual(error as? DesktopUsageError, corruption == "account" ? .accountMismatch : .invalidResponse) }
            }
            let requests = await seen.paths
            XCTAssertEqual(requests, ["/api/user/self", "/desktop/v1/usage", "interval"])
        }
    }

    func testUnsafeOrMissingUsernameStillPermitsOwnHourlyAndLogEvidence() async throws {
        for username in [nil, "", " ", "%"] {
            let fixture = UsageFixture(events: [.init(hour: 14)], aggregateOverride: UsageFixture.newAPIShell)
            let seen = ShortUsageRequests()
            let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
                _ = await seen.record(request)
                if request.url?.path == "/api/user/self" {
                    var data: [String: Any] = ["id": 123]
                    data["username"] = username
                    return UsageFixture.json(data)
                }
                return try await fixture.respond(request, limit: limit)
            })
            let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                                quotaPerUSD: 1, calendarSpan: .month)
            XCTAssertEqual(report.calls, 1)
            XCTAssertEqual(report.cost, 170)
            XCTAssertEqual(report.cacheRate, 10)
            let requests = await seen.paths
            XCTAssertFalse(requests.contains("/api/log/self/stat"))
        }
    }

    func testNativeDenialDoesNotReadOtherSources() async throws {
        for status in [401, 403] {
            for deniedPath in ["/desktop/v1/usage", "/api/log/self/stat", "/api/log/self/export", "/api/log/self", "/api/data/self"] {
                let fixture = UsageFixture(events: [.init(hour: 14)], aggregateOverride: UsageFixture.newAPIShell)
                let seen = ShortUsageRequests()
                let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
                    _ = await seen.record(request)
                    if request.url?.path == deniedPath { return UsageFixture.http(status: status) }
                    if request.url?.path == "/api/log/self/export" { return UsageFixture.http(status: 422) }
                    return try await fixture.respond(request, limit: limit)
                })
                do {
                    _ = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                               quotaPerUSD: 1, calendarSpan: .month)
                    XCTFail("Authorization failure returned usage")
                } catch { XCTAssertEqual(error as? DesktopUsageError, status == 401 ? .unauthorized : .forbidden) }
                let paths = await seen.paths
                XCTAssertEqual(paths.last, deniedPath)
                XCTAssertEqual(paths.filter { $0 == deniedPath }.count, 1)
                XCTAssertFalse(paths.contains("interval"))
            }
        }
    }

    func testCappedPageRemainsALowerBoundAndPairedCacheIsASample() async throws {
        let events = (0..<100).map { UsageFixture.Event(hour: 14, second: $0, quota: 0, other: #"{"cache_tokens":0}"#) }
        let fixture = UsageFixture(events: events, endpointAvailable: false)
        let service = DesktopUsageService(cacheDirectory: nil, now: { UsageFixture.now }, transport: { request, limit in
            if request.url?.path == "/api/log/self/export" { return UsageFixture.http(status: 422) }
            let response = try await fixture.respond(request, limit: limit)
            guard request.url?.path == "/api/log/self",
                  let envelope = try JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                  var data = envelope["data"] as? [String: Any] else { return response }
            data["total"] = 10_000
            return UsageFixture.json(data)
        })
        let report = try await service.load(accountID: 123, pat: "synthetic-a", range: .today,
                                            quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertEqual(report.calls, 10_000)
        XCTAssertEqual(report.callsScope, .observed)
        XCTAssertEqual(report.cost, 0)
        XCTAssertEqual(report.costScope, .consumptionLogs)
        XCTAssertEqual(report.cacheRate, 0)
        XCTAssertTrue(report.cacheIsSampled)
        let pages = await fixture.requests.filter { $0.path == "/api/log/self" }
        XCTAssertEqual(pages.map(\.page), [1])
    }

    func testLegacyOnlyModelsKeepTheirSubtotalAndOriginalBoundsOffline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UsageFixture(events: [.init(hour: 14)], endpointAvailable: true)
        let seed = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        _ = try await seed.load(accountID: 123, pat: "synthetic-a", range: .last24Hours, quotaPerUSD: 1, calendarSpan: .month)
        let url = directory.appendingPathComponent("123-last24Hours.json")
        let current = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: url))
        let legacy = UsageSnapshot(accountID: 123, updatedAt: current.updatedAt, latestDay: current.latestDay,
                                   credentialDigest: current.credentialDigest,
                                   shortModels: ["observed": UsageTotals(calls: 3_414, tokens: 700_000_001, quota: 70)])
        try JSONEncoder().encode(legacy).write(to: url)
        await fixture.setProfileStatus(503)
        let offline = DesktopUsageService(cacheDirectory: directory, now: { UsageFixture.now.addingTimeInterval(600) }, transport: {
            try await fixture.respond($0, limit: $1)
        })
        let report = try await offline.load(accountID: 123, pat: "synthetic-a", range: .last24Hours,
                                            quotaPerUSD: 1, calendarSpan: .month)
        XCTAssertTrue(report.isStale)
        XCTAssertEqual(report.calls, 3_414)
        XCTAssertEqual(report.tokens, 700_000_001)
        XCTAssertEqual(report.tokensScope, .observed)
        XCTAssertEqual(report.cost, 70)
        XCTAssertNil(report.cacheRate)
        XCTAssertEqual(report.intervalEnd, UsageFixture.now)
        XCTAssertTrue(report.hourly.allSatisfy { $0.cost == nil })
    }
}

private actor ShortUsageRequests {
    private(set) var paths: [String] = []

    func record(_ request: URLRequest) -> Bool {
        let url = request.url!
        let exact = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains { $0.name == "view" && $0.value == "interval" } == true
        paths.append(exact ? "interval" : url.path)
        return exact
    }
}

private final class ShortUsageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = UsageFixture.now

    func now() -> Date { lock.withLock { date } }

    func advance() { lock.withLock { date.addTimeInterval(60) } }
}
