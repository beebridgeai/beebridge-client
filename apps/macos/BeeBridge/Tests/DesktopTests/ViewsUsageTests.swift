import AppKit
import SwiftUI
import XCTest
@testable import BeeBridgeDesktop

final class ViewsUsageTests: XCTestCase {
    func testSourceControlIdentifiesNonOfficialAndUnconfirmedRestoreDestinations() {
        let original = DesktopToolState(installed: true, source: .bee, canRestore: true, restoreDestination: .other)
        let official = DesktopToolState(installed: true, source: .bee, canRestore: true, restoreDestination: .official)
        let unknown = DesktopToolState(installed: true, source: .bee)
        XCTAssertTrue(original.restoresOriginalService)
        XCTAssertFalse(official.restoresOriginalService)
        XCTAssertTrue(unknown.restoresOriginalService)
    }

    func testEmptyModelSummaryKeepsZeroScopedToRecordedDates() {
        func report(calls: Int64?, partial: Bool) -> UsageReport {
            UsageReport(calls: calls, tokens: nil, cost: nil, cacheRate: nil,
                        daily: [], calendar: [], models: [], updatedAt: .distantPast,
                        isStale: false, summaryIsPartial: partial)
        }

        XCTAssertEqual(report(calls: 0, partial: true).emptyModelsText, "有记录的日期没有模型请求。")
        XCTAssertEqual(report(calls: nil, partial: true).emptyModelsText, "暂无按模型统计。")
        XCTAssertEqual(report(calls: 0, partial: false).emptyModelsText, "此时间段没有模型请求。")
    }

    func testHeatmapClassifiesMeasuredZeroAndMissingMetricsSeparately() {
        let day = UsageDay(id: "2026-12-07", calls: 0, tokens: 100, cost: nil)
        XCTAssertEqual(DesktopHeatMetric.requests.level(day, peak: 0), 0)
        XCTAssertEqual(DesktopHeatMetric.tokens.level(day, peak: 400), 1)
        XCTAssertNil(DesktopHeatMetric.cost.level(day, peak: 10))
    }

    func testHeatmapUsesOriginalQuantityAtBucketBoundaries() {
        let measured = UsageDay(id: "2026-12-06", calls: nil, tokens: 1_001, cost: Decimal(string: "0.0126"))
        XCTAssertEqual(DesktopHeatMetric.tokens.level(measured, peak: 4_000), 2)
        XCTAssertEqual(DesktopHeatMetric.cost.level(measured, peak: Decimal(string: "0.05")!), 2)
        XCTAssertEqual(DesktopHeatMetric.tokens.level(measured, peak: 1_001), 4)
    }

    func testUsageFilterOrderAndDateTextUseTheSelectedWindow() {
        XCTAssertEqual(UsageRange.allCases.map(\.desktopTitle), ["近24小时", "今天", "昨天", "近7天", "近30天"])
        let days = ["2026-11-30", "2026-12-01"].map { UsageDay(id: $0, calls: nil, tokens: nil, cost: nil) }
        func report(_ dates: [UsageDay]) -> UsageReport {
            UsageReport(calls: nil, tokens: nil, cost: nil, cacheRate: nil, daily: dates, calendar: days,
                        models: [], updatedAt: .distantPast, isStale: false)
        }
        XCTAssertEqual(UsageRange.last7Days.desktopDates(for: report(days)), "2026-11-30 至 2026-12-01")
        XCTAssertEqual(UsageRange.yesterday.desktopDates(for: report([days[0]])), "2026-11-30")
        XCTAssertNil(UsageRange.last24Hours.desktopDates(for: report(days)))
    }

    func testRollingRangeShowsShanghaiTimesFromTheReportEvenWhenStale() {
        let end = UsageFixture.now
        let report = UsageReport(calls: nil, tokens: nil, cost: nil, cacheRate: nil, daily: [], calendar: [],
                                 models: [], updatedAt: end.addingTimeInterval(120), isStale: true,
                                 intervalStart: end.addingTimeInterval(-86_400), intervalEnd: end)
        XCTAssertEqual(UsageRange.last24Hours.desktopDates(for: report), "2026-12-06 15:49:00 至 2026-12-07 15:49:00")
    }

    func testMonthCalendarAlignsAcrossTheMonthBoundaryAndNavigatesVisibleDays() {
        let grid = DesktopUsageCalendarGrid(firstDay: "2026-10-31", count: 30)
        XCTAssertEqual(grid.weekCount, 5)
        XCTAssertNil(grid.index(in: 0, weekday: 0))
        XCTAssertEqual(grid.index(in: 0, weekday: 5), 0) // October 31 is Saturday.
        XCTAssertEqual(grid.index(in: 0, weekday: 6), 1) // November 1 is Sunday.
        XCTAssertEqual(grid.index(in: 1, weekday: 0), 2)
        XCTAssertEqual(grid.index(in: 4, weekday: 6), 29)
        XCTAssertNil(grid.index(in: 5, weekday: 0))
        XCTAssertEqual(grid.selection(0, moving: .leftArrow, span: .month), 0)
        XCTAssertEqual(grid.selection(1, moving: .rightArrow, span: .month), 2)
        XCTAssertEqual(grid.selection(1, moving: .downArrow, span: .month), 8)
        XCTAssertEqual(grid.selection(8, moving: .upArrow, span: .month), 1)
        XCTAssertEqual(grid.selection(24, moving: .downArrow, span: .month), 24)
        XCTAssertEqual(grid.selection(21, moving: .home, span: .month), 0)
        XCTAssertEqual(grid.selection(0, moving: .end, span: .month), 29)
        let sixWeeks = DesktopUsageCalendarGrid(firstDay: "2026-11-01", count: 30)
        XCTAssertEqual(sixWeeks.weekCount, 6)
        XCTAssertEqual(sixWeeks.index(in: 5, weekday: 0), 29)
        XCTAssertNil(sixWeeks.index(in: 5, weekday: 1))
    }

    func testAnnualHeatmapKeepsSameWeekdayAndSkipsFutureCells() {
        let grid = DesktopUsageCalendarGrid(firstDay: "2025-12-08", count: 365)
        XCTAssertEqual(grid.week(for: 364), 52)
        XCTAssertEqual(grid.selection(364, moving: .leftArrow, span: .year), 357)
        XCTAssertEqual(grid.selection(357, moving: .rightArrow, span: .year), 364)
        XCTAssertEqual(grid.selection(358, moving: .rightArrow, span: .year), 358)
        XCTAssertEqual(grid.selection(364, moving: .downArrow, span: .year), 364)
        XCTAssertEqual(grid.selection(6, moving: .downArrow, span: .year), 6)
        XCTAssertEqual(grid.selection(7, moving: .upArrow, span: .year), 7)
    }

    @MainActor
    func testMonthCalendarFitsDesktopContentAtBothWindowWidths() {
        let days = UsagePeriod(now: UsageFixture.now).calendar.suffix(30).map {
            UsageDay(id: $0.id, calls: 1, tokens: 141_821, cost: 7)
        }
        for width in [720 - 154 - 2 * 19, 1060 - 188 - 2 * 32] {
            let heatmap = DesktopUsageHeatmap(days: days, span: .constant(.month), isLoading: false)
            let fittingSize = NSHostingView(rootView: heatmap.frame(width: CGFloat(width))).fittingSize
            XCTAssertEqual(fittingSize.width, CGFloat(width), accuracy: 1)
            XCTAssertGreaterThan(fittingSize.height, 200)
            XCTAssertLessThan(fittingSize.height, 390)
        }
    }
}
