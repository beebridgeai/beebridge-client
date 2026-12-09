import AppKit
import SwiftUI
import XCTest
@testable import BeeBridgeDesktop

final class HourlyChartTests: XCTestCase {
    private let midnight = UsagePeriod(now: UsageFixture.now).today.start

    func testRollingWindowLabelsItsClippedBoundsAndShanghaiMidnight() {
        let data = DesktopUsageTrendData(report: report(rollingHours()), range: .last24Hours)

        XCTAssertEqual(data.bars.count, 25)
        XCTAssertEqual(data.hourlyBounds?.start, "12-06 15:49:17")
        XCTAssertEqual(data.hourlyBounds?.end, "12-07 15:49:17")
        XCTAssertEqual(data.bars.first?.detail, "12-06 15:49:17 至 16:00")
        XCTAssertEqual(data.bars.last?.detail, "12-07 15:00 至 15:49:17")
        XCTAssertEqual(data.bars[8].interval, "北京时间 2026-12-06 23:00 至 2026-12-07 00:00")
        XCTAssertEqual(data.bars[9].dayChange, "12-07")
        XCTAssertEqual(data.bars[9].axisLabel, "00:00")
        XCTAssertEqual(data.bars.compactMap(\.dayChange), ["12-07"])
        XCTAssertEqual(data.selection(8, moving: .rightArrow), 9)
        XCTAssertEqual(data.selection(9, moving: .leftArrow), 8)
        XCTAssertEqual(data.selection(9, moving: .home), 0)
        XCTAssertEqual(data.selection(0, moving: .end), 24)
        XCTAssertEqual(data.selection(24, moving: .rightArrow), 24)
        let advanced = DesktopUsageTrendData(report: report(rollingHours(offset: 60)), range: .last24Hours)
        XCTAssertEqual(advanced.bars.map(\.id), data.bars.map(\.id))
        XCTAssertEqual(advanced.hourlyBounds?.start, "12-06 15:50:17")
    }

    func testDayRangesShowTheExclusiveBoundaryAndKeepZeroDistinctFromUnknown() {
        let hours: [UsageHour] = [
            .init(start: midnight, end: midnight + 3_600, cost: 0),
            .init(start: midnight + 3_600, end: midnight + 7_200, cost: nil),
            .init(start: midnight + 7_200, end: midnight + 7_201, cost: Decimal(string: "0.0000004"))
        ]
        let today = DesktopUsageTrendData(report: report(hours), range: .today)
        XCTAssertEqual(today.bars.count, 3)
        XCTAssertEqual(today.hourlyBounds?.start, "12-07 00:00")
        XCTAssertEqual(today.hourlyBounds?.end, "12-07 02:00:01")
        XCTAssertEqual(today.bars.last?.detail, "12-07 02:00 至 02:00:01")
        XCTAssertEqual(today.bars.map { today.costLabel($0.cost) }, ["$0.00", "费用未知", "<$0.000001"])

        let yesterdayHours = (0..<24).map { index in
            let start = midnight - 86_400 + Int64(index) * 3_600
            return UsageHour(start: start, end: start + 3_600, cost: 0)
        }
        let yesterday = DesktopUsageTrendData(report: report(yesterdayHours), range: .yesterday)
        XCTAssertEqual(yesterday.bars.count, 24)
        XCTAssertTrue(yesterday.hasCost)
        XCTAssertEqual(yesterday.hourlyBounds?.start, "12-06 00:00")
        XCTAssertEqual(yesterday.hourlyBounds?.end, "12-07 00:00")
        XCTAssertEqual(yesterday.bars.last?.detail, "12-06 23:00 至 12-07 00:00")
    }

    @MainActor
    func testLegacyShortRangeHasNoDailyBar() {
        let unknown = (0..<24).map { index in
            let start = midnight - 86_400 + Int64(index) * 3_600
            return UsageHour(start: start, end: start + 3_600, cost: nil)
        }
        for hours in [[], unknown] {
            let chart = DesktopUsageTrend(report: report(hours), range: .yesterday)
            let size = NSHostingView(rootView: chart.frame(width: 528)).fittingSize
            XCTAssertLessThan(size.height, 136, "Unavailable hourly costs should have an empty state")
        }
        for range in [UsageRange.last7Days, .last30Days] {
            let data = DesktopUsageTrendData(report: report(rollingHours()), range: range)
            XCTAssertEqual(data.bars.map(\.id), ["2026-12-06"])
            XCTAssertTrue(data.hasCost)
            XCTAssertNil(data.hourlyBounds)
        }
    }

    @MainActor
    func testTwentyFiveHourlyBarsFitBothWindowWidths() {
        let chart = DesktopUsageTrend(report: report(rollingHours()), range: .last24Hours)
        for width in [720 - 154 - 2 * 19, 1060 - 188 - 2 * 32] {
            let size = NSHostingView(rootView: chart.frame(width: CGFloat(width))).fittingSize
            XCTAssertEqual(size.width, CGFloat(width), accuracy: 1)
            XCTAssertGreaterThan(size.height, 170)
            XCTAssertLessThan(size.height, 260)
        }
    }

    private func rollingHours(offset: Int64 = 0) -> [UsageHour] {
        let end = Int64(UsageFixture.now.timeIntervalSince1970) + 17 + offset
        let start = end - 86_400
        let firstHour = start / 3_600 * 3_600
        return (0..<25).map { index in
            let hour = firstHour + Int64(index) * 3_600
            let cost: Decimal? = index.isMultiple(of: 7) ? nil : Decimal(index % 5)
            return UsageHour(start: max(start, hour), end: min(end, hour + 3_600), cost: cost)
        }
    }

    private func report(_ hours: [UsageHour]) -> UsageReport {
        UsageReport(calls: 4, tokens: 50, cost: 12, cacheRate: nil,
                    daily: [UsageDay(id: "2026-12-06", calls: 4, tokens: 50, cost: 12)],
                    calendar: [], models: [], updatedAt: UsageFixture.now, isStale: false, hourly: hours)
    }
}
