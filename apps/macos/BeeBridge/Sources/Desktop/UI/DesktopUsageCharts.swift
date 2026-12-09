import SwiftUI

enum DesktopHeatMetric: String, CaseIterable {
    case tokens = "Token"
    case requests = "请求"
    case cost = "费用"

    func value(_ day: UsageDay) -> Decimal? {
        switch self {
        case .tokens: return day.tokens.map { Decimal($0) }
        case .requests: return day.calls.map { Decimal($0) }
        case .cost: return day.cost
        }
    }

    func level(_ day: UsageDay, peak: Decimal) -> Int? {
        guard let value = value(day), !value.isNaN, value >= 0 else { return nil }
        guard value > 0 else { return 0 }
        guard peak > 0 else { return 1 }
        // Compare original values so compact presentation and floating-point rounding do not drive buckets.
        for level in 1...3 where value <= (peak / 4) * Decimal(level) { return level }
        return 4
    }
}

struct DesktopUsageCalendarGrid {
    let count: Int
    private let leadingDays: Int

    init(firstDay: String?, count: Int) {
        self.count = count
        let parts = firstDay?.split(separator: "-").compactMap { Int($0) } ?? []
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        if parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) {
            leadingDays = (calendar.component(.weekday, from: date) + 5) % 7
        } else {
            leadingDays = 0
        }
    }

    var weekCount: Int { (count + leadingDays + 6) / 7 }

    func week(for index: Int) -> Int { (index + leadingDays) / 7 }

    func index(in week: Int, weekday: Int) -> Int? {
        let index = week * 7 + weekday - leadingDays
        return (0..<count).contains(index) ? index : nil
    }

    func selection(_ current: Int, moving key: KeyEquivalent, span: UsageCalendarSpan) -> Int {
        let weekday = (current + leadingDays) % 7
        let target: Int
        switch (span, key) {
        case (.month, .leftArrow): target = current - 1
        case (.month, .rightArrow): target = current + 1
        case (.month, .upArrow), (.year, .leftArrow): target = current - 7
        case (.month, .downArrow), (.year, .rightArrow): target = current + 7
        case (.year, .upArrow) where weekday > 0: target = current - 1
        case (.year, .downArrow) where weekday < 6: target = current + 1
        case (_, .home): target = 0
        case (_, .end): target = count - 1
        default: return current
        }
        return (0..<count).contains(target) ? target : current
    }
}

struct DesktopUsageHeatmap: View {
    let days: [UsageDay]
    @Binding var span: UsageCalendarSpan
    let isLoading: Bool
    @State private var metric = DesktopHeatMetric.tokens
    @State private var selectedID: String?
    @State private var hoveredID: String?
    @FocusState private var focused: Bool

    private static let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
    private let yearGap: CGFloat = 3
    private let yearCellSide: CGFloat = 11
    private let monthCellHeight: CGFloat = 33

    private var selectedIndex: Int { days.firstIndex(where: { $0.id == selectedID }) ?? max(0, days.count - 1) }
    private var knownPeak: Decimal { days.compactMap(metric.value).filter { !$0.isNaN }.max() ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            if days.isEmpty {
                calendarStatus
            } else {
                chart
                detail(days.first(where: { $0.id == hoveredID }) ?? days[selectedIndex])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15)
        .desktopCard()
        .onChange(of: days.map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
            hoveredID = nil
        }
        .onChange(of: span) { _, _ in
            selectedID = nil
            hoveredID = nil
        }
        .onChange(of: isLoading) { _, _ in hoveredID = nil }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top) {
                title.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 14)
                controls
            }
            VStack(alignment: .leading, spacing: 8) {
                title
                controls
            }
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 3) {
            DesktopSectionTitle(title: "用量热力图")
            if let start = days.first?.id, let end = days.last?.id {
                Text("\(start) 至 \(end)")
                    .font(.caption).monospacedDigit().foregroundStyle(DesktopPalette.mutedInk)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("热力图时间范围", selection: $span) {
                Text("近30天").tag(UsageCalendarSpan.month)
                Text("近一年").tag(UsageCalendarSpan.year)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
            .accessibilityLabel("热力图时间范围")
            metrics
        }
    }

    private var metrics: some View {
        Picker("热力图指标", selection: $metric) {
            ForEach(DesktopHeatMetric.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 160)
        .accessibilityLabel("热力图指标")
    }

    private var calendarStatus: some View {
        HStack(spacing: 8) {
            if isLoading { ProgressView().controlSize(.small) }
            Text(isLoading ? "正在加载日历…" : "暂无日历数据。")
                .font(.callout).foregroundStyle(DesktopPalette.mutedInk)
        }
        .frame(maxWidth: .infinity, minHeight: 68)
        .accessibilityElement(children: .combine)
    }

    private var chart: some View {
        let grid = DesktopUsageCalendarGrid(firstDay: days.first?.id, count: days.count)
        let peak = knownPeak
        return Group {
            if span == .month {
                monthChart(grid, peak: peak)
            } else {
                yearChart(grid, peak: peak)
            }
        }
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end], phases: [.down, .repeat]) { key in
            guard !days.isEmpty else { return .ignored }
            hoveredID = nil
            selectedID = days[grid.selection(selectedIndex, moving: key.key, span: span)].id
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("每日用量日历")
        .accessibilityHint("方向键浏览日期，Home 和 End 跳转至首日或末日")
    }

    private func monthChart(_ grid: DesktopUsageCalendarGrid, peak: Decimal) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 5) {
            GridRow {
                ForEach(Self.weekdays, id: \.self) { weekday in
                    Text(weekday).font(.caption.weight(.medium)).foregroundStyle(DesktopPalette.heatInk)
                        .padding(.leading, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
            ForEach(0..<grid.weekCount, id: \.self) { week in
                GridRow {
                    ForEach(0..<7, id: \.self) { weekday in
                        if let index = grid.index(in: week, weekday: weekday) {
                            cell(days[index], at: index, peak: peak, showsDate: true)
                        } else {
                            Color.clear.frame(height: monthCellHeight).accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    private func yearChart(_ grid: DesktopUsageCalendarGrid, peak: Decimal) -> some View {
        HStack(alignment: .top, spacing: 5) {
            yearWeekdays
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: yearGap) {
                        ForEach(0..<grid.weekCount, id: \.self) { week in
                            column(week, grid: grid, peak: peak).id(week)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 5)
                }
                .defaultScrollAnchor(.trailing)
                .onAppear { proxy.scrollTo(grid.week(for: selectedIndex), anchor: .trailing) }
                .onChange(of: selectedIndex) { _, _ in
                    if focused { proxy.scrollTo(grid.week(for: selectedIndex)) }
                    else if selectedID == nil { proxy.scrollTo(grid.week(for: selectedIndex), anchor: .trailing) }
                }
            }
        }
    }

    private var yearWeekdays: some View {
        VStack(alignment: .leading, spacing: yearGap) {
            Color.clear.frame(height: 14)
            ForEach(Self.weekdays.indices, id: \.self) { weekday in
                Text(weekday.isMultiple(of: 2) ? Self.weekdays[weekday] : "")
                    .font(.system(size: 9)).foregroundStyle(DesktopPalette.heatInk).frame(height: yearCellSide)
            }
        }
        .frame(width: 26, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func column(_ week: Int, grid: DesktopUsageCalendarGrid, peak: Decimal) -> some View {
        VStack(alignment: .leading, spacing: yearGap) {
            Text(monthLabel(week, grid: grid)).font(.system(size: 9)).foregroundStyle(DesktopPalette.heatInk)
                .fixedSize().frame(width: yearCellSide, height: 14, alignment: .leading).accessibilityHidden(true)
            ForEach(0..<7, id: \.self) { weekday in
                if let index = grid.index(in: week, weekday: weekday) {
                    cell(days[index], at: index, peak: peak, showsDate: false)
                } else {
                    Color.clear.frame(width: yearCellSide, height: yearCellSide).accessibilityHidden(true)
                }
            }
        }
    }

    private func monthLabel(_ week: Int, grid: DesktopUsageCalendarGrid) -> String {
        let weekDays = (0..<7).compactMap { grid.index(in: week, weekday: $0).map { days[$0] } }
        guard let monthDay = weekDays.first(where: { $0.id.hasSuffix("-01") }) ?? (week == 0 ? weekDays.first : nil),
              let month = Int(monthDay.id.dropFirst(5).prefix(2)) else { return "" }
        return "\(month)月"
    }

    private func cell(_ day: UsageDay, at index: Int, peak: Decimal, showsDate: Bool) -> some View {
        let selected = index == selectedIndex || day.id == hoveredID
        let level = metric.level(day, peak: peak)
        let darkFill = level == 4
        let radius: CGFloat = showsDate ? 6 : 2
        let metrics = daySummary(day, exactTokens: true)
        return Button {
            selectedID = day.id
            focused = true
        } label: {
            Group {
                if showsDate {
                    monthDate(day.id, isFirst: index == 0, level: level)
                } else {
                    Color.clear.frame(width: yearCellSide, height: yearCellSide)
                }
            }
            .background { heatFill(level, radius: radius, hatchSpacing: showsDate ? 6 : 3) }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: radius)
                        .inset(by: showsDate && darkFill ? 2 : 0)
                        .strokeBorder(darkFill ? DesktopPalette.surface : DesktopPalette.heatOutline,
                                      lineWidth: showsDate ? 2 : 1.25)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("\(day.id)\n\(metrics)")
        .onHover { hovering in
            if hovering { hoveredID = day.id }
            else if hoveredID == day.id { hoveredID = nil }
        }
        .accessibilityLabel("\(day.id)，\(metrics)")
        .accessibilityAddTraits(index == selectedIndex ? [.isSelected] : [])
    }

    private func monthDate(_ id: String, isFirst: Bool, level: Int?) -> some View {
        let number = Int(id.suffix(2)).map { String($0) } ?? ""
        let ink: Color = switch level {
        case 4: DesktopPalette.surface
        case 3: .black
        default: DesktopPalette.heatOutline
        }
        return Text(isFirst || id.hasSuffix("-01") ? desktopShortDate(id) : number)
            .font(.callout.weight(.semibold)).monospacedDigit()
            .foregroundStyle(ink)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, minHeight: monthCellHeight, alignment: .leading)
    }

    private func detail(_ day: UsageDay) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(day.id).fontWeight(.semibold).monospacedDigit().foregroundStyle(DesktopPalette.ink)
                Text(daySummary(day)).foregroundStyle(DesktopPalette.heatInk)
            }
            .accessibilityElement(children: .combine)
            legend
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.caption)
    }

    private var legend: some View {
        HStack(spacing: 4) {
            heatSquare(nil, side: 9)
            Text("暂无数据").padding(.trailing, 6)
            Text("少")
            ForEach(0...4, id: \.self) { heatSquare($0, side: 9) }
            Text("多")
        }
        .foregroundStyle(DesktopPalette.heatInk)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("斜线代表数据未知，灰色代表零用量。紫色色阶由左至右表示用量逐渐增加")
    }

    private func heatSquare(_ level: Int?, side: CGFloat) -> some View {
        heatFill(level, radius: 2, hatchSpacing: 3).frame(width: side, height: side)
    }

    private func heatFill(_ level: Int?, radius: CGFloat, hatchSpacing: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(level.map { DesktopPalette.heatLevels[$0] } ?? DesktopPalette.heatUnknown)
            .overlay {
                if level == nil {
                    DesktopHatching(color: DesktopPalette.heatHatch, spacing: hatchSpacing)
                        .clipShape(RoundedRectangle(cornerRadius: radius))
                }
            }
    }

    private func daySummary(_ day: UsageDay, exactTokens: Bool = false) -> String {
        if day.tokens == nil && day.calls == nil && day.cost == nil { return "暂无历史数据" }
        let tokens = exactTokens ? desktopCount(day.tokens) : formatTokens(day.tokens)
        return "\(tokens) Token · \(desktopCount(day.calls)) 个请求 · \(formatUSD(day.cost))"
    }
}

private struct DesktopHatching: View {
    let color: Color
    var spacing: CGFloat = 3

    var body: some View {
        Canvas { context, size in
            var stripes = Path()
            for x in stride(from: -size.height, through: size.width, by: spacing) {
                stripes.move(to: CGPoint(x: x, y: size.height))
                stripes.addLine(to: CGPoint(x: x + size.height, y: 0))
            }
            context.stroke(stripes, with: .color(color), lineWidth: 0.8)
        }
        .accessibilityHidden(true)
    }
}

struct DesktopUsageBar: Identifiable {
    let id: String
    let cost: Decimal?
    let axisLabel: String
    let detail: String
    let interval: String
    var dayChange: String? = nil
    var calls: Int64? = nil
    var tokens: Int64? = nil
    var scope: UsageMeasurementScope? = nil
}

struct DesktopUsageTrendData {
    private static let shanghai = TimeZone(identifier: UsagePeriod.timeZone)!
    private static let locale = Locale(identifier: "en_US_POSIX")

    let isHourly: Bool
    let bars: [DesktopUsageBar]
    let hourlyBounds: (start: String, end: String)?

    init(report: UsageReport, range: UsageRange) {
        isHourly = range.summaryDays == nil
        guard isHourly else {
            bars = report.daily.map { day in
                DesktopUsageBar(id: day.id, cost: day.cost, axisLabel: desktopShortDate(day.id),
                                detail: desktopShortDate(day.id), interval: day.id)
            }
            hourlyBounds = nil
            return
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.shanghai
        var previousDay: Date?
        bars = report.hourly.map { hour in
            let start = Date(timeIntervalSince1970: TimeInterval(hour.start))
            let end = Date(timeIntervalSince1970: TimeInterval(hour.end))
            let hourStart = calendar.dateInterval(of: .hour, for: start)?.start ?? start
            let day = calendar.startOfDay(for: start)
            let endClock = Self.clock(end)
            let crossesMidnight = !calendar.isDate(end, inSameDayAs: start)
            let dayChange = previousDay != nil && previousDay != day ? Self.monthDay(start) : nil
            previousDay = day
            let cost = hour.cost.flatMap { $0.isNaN ? nil : $0 }
            return DesktopUsageBar(
                // The first bucket keeps its identity as a rolling window trims more of it.
                id: String(Int64(hourStart.timeIntervalSince1970)), cost: cost, axisLabel: Self.clock(hourStart),
                detail: "\(Self.shortTimestamp(start)) 至 \(crossesMidnight ? Self.shortTimestamp(end) : endClock)",
                interval: "北京时间 \(Self.timestamp(start)) 至 \(crossesMidnight ? Self.timestamp(end) : endClock)",
                dayChange: dayChange, calls: hour.calls, tokens: hour.tokens, scope: hour.scope
            )
        }
        if let first = report.hourly.first, let last = report.hourly.last {
            let start = Date(timeIntervalSince1970: TimeInterval(first.start))
            let end = Date(timeIntervalSince1970: TimeInterval(last.end))
            hourlyBounds = (Self.shortTimestamp(start), Self.shortTimestamp(end))
        } else {
            hourlyBounds = nil
        }
    }

    var hasCost: Bool { bars.contains { $0.cost != nil } }

    func detailLabel(_ bar: DesktopUsageBar, exactTokens: Bool = false) -> String {
        var parts = [costLabel(bar.cost)]
        if isHourly {
            if let calls = bar.calls { parts.append("\(desktopCount(calls)) 请求") }
            if let tokens = bar.tokens { parts.append("\(exactTokens ? desktopCount(tokens) : formatTokens(tokens)) Tokens") }
            if let scope = bar.scope?.desktopFoot { parts.append(scope) }
        }
        return parts.joined(separator: " · ")
    }

    func selection(_ current: Int, moving key: KeyEquivalent) -> Int {
        switch key {
        case .leftArrow: return max(0, current - 1)
        case .rightArrow: return min(bars.count - 1, current + 1)
        case .home: return 0
        case .end: return bars.count - 1
        default: return current
        }
    }

    func costLabel(_ cost: Decimal?) -> String {
        guard isHourly else { return formatUSD(cost) }
        guard let cost, !cost.isNaN else { return "费用未知" }
        if cost > 0, cost < Decimal(1) / 1_000_000 { return "<$0.000001" }
        return cost.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
            .precision(.fractionLength(2...6)).rounded(rule: .toNearestOrAwayFromZero))
    }

    private static func monthDay(_ date: Date) -> String {
        format(date, as: "\(month: .twoDigits)-\(day: .twoDigits)")
    }

    private static func clock(_ date: Date) -> String {
        let time = format(date, as: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)")
        let seconds = format(date, as: "\(second: .twoDigits)")
        return seconds == "00" ? time : "\(time):\(seconds)"
    }

    private static func timestamp(_ date: Date) -> String {
        let year = format(date, as: "\(year: .defaultDigits)")
        return "\(year)-\(shortTimestamp(date))"
    }

    private static func shortTimestamp(_ date: Date) -> String {
        "\(monthDay(date)) \(clock(date))"
    }

    private static func format(_ date: Date, as format: Date.FormatString) -> String {
        date.formatted(Date.VerbatimFormatStyle(format: format, locale: locale, timeZone: shanghai,
                                                calendar: Calendar(identifier: .gregorian)))
    }
}

struct DesktopUsageTrend: View {
    private static let barFill = LinearGradient(colors: [Color(desktopHex: 0xD5B771), Color(desktopHex: 0xEDDBAF)],
                                                startPoint: .top, endPoint: .bottom)
    private static let selectedBarFill = LinearGradient(colors: [Color(desktopHex: 0x936D2B), Color(desktopHex: 0xBD974F)],
                                                        startPoint: .top, endPoint: .bottom)

    private let data: DesktopUsageTrendData
    private let range: UsageRange
    @State private var selectedID: String?
    @State private var hoveredID: String?
    @FocusState private var focused: Bool

    init(report: UsageReport, range: UsageRange) {
        data = DesktopUsageTrendData(report: report, range: range)
        self.range = range
    }

    private var bars: [DesktopUsageBar] { data.bars }
    private var selectedIndex: Int { bars.firstIndex(where: { $0.id == selectedID }) ?? max(0, bars.count - 1) }
    private var detailBar: DesktopUsageBar? {
        guard !bars.isEmpty else { return nil }
        return bars.first(where: { $0.id == hoveredID }) ?? bars[selectedIndex]
    }
    private var peak: Decimal { max(bars.compactMap(\.cost).max() ?? 0, 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if data.hasCost {
                plot(peak: peak)
            } else {
                Text(data.isHourly ? "此时间段暂无小时费用。" : "此时间段暂无每日费用。")
                    .font(.callout).foregroundStyle(DesktopPalette.mutedInk)
                    .frame(maxWidth: .infinity, minHeight: 70)
            }
        }
        .padding(15)
        .desktopCard()
        .onChange(of: bars.map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
            hoveredID = nil
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                title.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                detail
            }
            VStack(alignment: .leading, spacing: 5) {
                title
                detail
            }
        }
    }

    private var title: some View {
        DesktopSectionTitle(title: data.isHourly ? "\(range.desktopTitle)逐小时消费" : "\(range.desktopTitle)消费")
    }

    @ViewBuilder private var detail: some View {
        if (!data.isHourly || data.hasCost), let bar = detailBar {
            Text("\(bar.detail) · \(data.detailLabel(bar))")
                .font(.callout).foregroundStyle(DesktopPalette.chartInk).monospacedDigit()
        }
    }

    private func plot(peak: Decimal) -> some View {
        let showScale = peak > 0 || data.isHourly
        return HStack(alignment: .top, spacing: 6) {
            if showScale {
                VStack(alignment: .trailing) {
                    if peak > 0 {
                        Text(data.costLabel(peak))
                        Spacer()
                        Text(data.costLabel(peak / 2))
                    }
                    Spacer()
                    Text("$0")
                }
                .font(.caption2).monospacedDigit().foregroundStyle(DesktopPalette.mutedInk)
                .frame(height: 117)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
                .frame(maxWidth: 73, alignment: .trailing)
                .accessibilityHidden(true)
            }
            VStack(spacing: 5) {
                HStack(alignment: .bottom, spacing: data.isHourly ? 0 : bars.count > 7 ? 2 : 6) {
                    ForEach(bars) { item in bar(item, peak: peak) }
                }
                .frame(height: 116, alignment: .bottom)
                .background {
                    VStack(spacing: 0) {
                        rule
                        Spacer(minLength: 0)
                        if peak > 0 { rule; Spacer(minLength: 0) }
                        rule
                    }
                    .accessibilityHidden(true)
                }
                if let bounds = data.hourlyBounds {
                    hourlyAxis(start: bounds.start, end: bounds.end)
                    if bars.contains(where: { $0.cost == nil }) { unknownCostLegend }
                } else {
                    HStack {
                        ForEach(axisDays) { bar in
                            Text(bar.axisLabel)
                                .frame(maxWidth: .infinity)
                                .lineLimit(1)
                        }
                    }
                    .font(.caption2).monospacedDigit().foregroundStyle(DesktopPalette.mutedInk).accessibilityHidden(true)
                }
            }
        }
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end], phases: [.down, .repeat]) { key in
            hoveredID = nil
            selectedID = bars[data.selection(selectedIndex, moving: key.key)].id
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(data.isHourly ? "北京时间逐小时消费" : "每日消费趋势")
        .accessibilityHint(data.isHourly ? "用左右方向键浏览每个小时，Home 和 End 跳转至首项或末项" : "用左右方向键浏览每天的费用")
    }

    private func hourlyAxis(start: String, end: String) -> some View {
        VStack(spacing: 3) {
            GeometryReader { proxy in
                let step = proxy.size.width / CGFloat(bars.count)
                let tickInterval = Int((60 / max(step, 1)).rounded(.up))
                let midnight = bars.firstIndex { $0.dayChange != nil }
                ForEach(bars.indices, id: \.self) { index in
                    let x = step * CGFloat(index)
                    let isMidnight = index == midnight
                    let labelFits = x >= 36 && x <= proxy.size.width - 36
                    if isMidnight || (index > 0 && labelFits && (index - (midnight ?? 0)).isMultiple(of: tickInterval)) {
                        let label = bars[index].dayChange.map { "\($0) \(bars[index].axisLabel)" } ?? bars[index].axisLabel
                        Text(label)
                            .fontWeight(isMidnight ? .semibold : .regular)
                            .fixedSize()
                            .position(x: isMidnight ? min(max(x, 36), proxy.size.width - 36) : x, y: 7)
                    }
                }
            }
            .frame(height: bars.count > 1 ? 14 : 0)
            .accessibilityHidden(true)
            HStack {
                Text(start).accessibilityLabel("北京时间起点 \(start)")
                Spacer(minLength: 8)
                Text(end).accessibilityLabel("北京时间终点 \(end)")
            }
        }
        .font(.caption2).monospacedDigit().foregroundStyle(DesktopPalette.mutedInk)
    }

    private var unknownCostLegend: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2)
                .fill(DesktopPalette.mutedSurface)
                .frame(width: 12, height: 7)
                .overlay { unknownHatching.clipShape(RoundedRectangle(cornerRadius: 2)) }
            Text("费用未知")
        }
        .font(.caption2)
        .foregroundStyle(DesktopPalette.mutedInk)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("斜线标记表示该小时费用未知")
    }

    private var unknownHatching: some View { DesktopHatching(color: DesktopPalette.mutedInk.opacity(0.5)) }

    private var axisDays: [DesktopUsageBar] {
        if bars.count <= 7 { return bars }
        return (0...4).map { part in bars[(bars.count - 1) * part / 4] }
    }

    private var rule: some View { Rectangle().fill(DesktopPalette.chartRule).frame(height: 1) }

    private func bar(_ bar: DesktopUsageBar, peak: Decimal) -> some View {
        let active = bar.id == (hoveredID ?? bars[selectedIndex].id)
        let knownFill = active ? Self.selectedBarFill : Self.barFill
        let fill = bar.cost == nil ? AnyShapeStyle(DesktopPalette.mutedSurface) : AnyShapeStyle(knownFill)
        let height = peak > 0 && bar.cost != nil ? NSDecimalNumber(decimal: (bar.cost ?? 0) / peak).doubleValue * 113 : 0
        let minimumHeight: CGFloat = data.isHourly && bar.cost != 0 ? 4 : 2
        let maximumWidth: CGFloat = data.isHourly ? 44 : (bars.count <= 2 ? 60 : .infinity)
        let padding: CGFloat = data.isHourly ? 1 : (bars.count > 7 ? 0 : 7)
        let detail = data.detailLabel(bar, exactTokens: true)
        return Button {
            hoveredID = nil
            selectedID = bar.id
            focused = true
        } label: {
            ZStack(alignment: .bottom) {
                Rectangle().fill(.clear).contentShape(Rectangle())
                RoundedRectangle(cornerRadius: 3)
                    .fill(fill)
                    .frame(height: bar.cost == nil ? 7 : max(minimumHeight, height))
                    .frame(maxWidth: maximumWidth)
                    .overlay {
                        if bar.cost == nil {
                            unknownHatching.clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .allowsHitTesting(false)
                    .padding(.horizontal, padding)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(alignment: .leading) {
                if bar.dayChange != nil { DesktopPalette.chartRule.frame(width: 1) }
            }
            .background {
                if data.isHourly && active {
                    RoundedRectangle(cornerRadius: 3).fill(DesktopPalette.goldSoft.opacity(0.4))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focusable(false)
        .help("\(bar.interval)\n\(detail)")
        .accessibilityLabel("\(bar.interval) · \(detail)")
        .accessibilityAddTraits(bar.id == bars[selectedIndex].id ? [.isSelected] : [])
        .onHover { hovering in
            if hovering { hoveredID = bar.id }
            else if hoveredID == bar.id { hoveredID = nil }
        }
    }
}
