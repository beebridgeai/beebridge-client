import SwiftUI

@MainActor
struct DesktopUsageView: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DesktopHeading(title: "账户用量", subtitle: "蜂桥账户的全部 API Key，按北京时间统计。")
            if store.account == nil {
                DesktopConnectCard(store: store)
                if let message = store.accountMessage { DesktopInlineNotice(text: message) }
            } else {
                rangeControl
                if let report = store.usage {
                    summary(report)
                } else if store.busyUsage {
                    HStack(spacing: 9) {
                        ProgressView().controlSize(.small)
                        Text("正在加载账户用量…").font(.callout).foregroundStyle(DesktopPalette.mutedInk)
                    }
                    .frame(maxWidth: .infinity, minHeight: 112)
                    .desktopCard()
                    .accessibilityElement(children: .combine)
                } else if let message = store.usageMessage {
                    DesktopEmptyCard(title: "用量同步失败", message: message, symbol: "exclamationmark.triangle") {
                        Button(store.needsReconnect ? "重新连接" : "重试") {
                            if store.needsReconnect {
                                store.sheet = .account
                            } else {
                                store.refresh()
                            }
                        }
                        .buttonStyle(DesktopActionStyle())
                        .disabled(store.busyAccount)
                    }
                } else if store.needsReconnect {
                    DesktopEmptyCard(title: "需要重新连接", message: "重新授权后可查看账户用量。", symbol: "person.crop.circle.badge.exclamationmark") {
                        Button("重新连接") { store.sheet = .account }
                            .buttonStyle(DesktopActionStyle())
                            .disabled(store.busyAccount)
                    }
                } else {
                    DesktopEmptyCard(title: "暂无用量数据", message: "刷新以获取此时间段的用量。", symbol: "chart.bar.xaxis") {
                        EmptyView()
                    }
                }
                if !store.needsReconnect {
                    heatmap
                }
                if let report = store.usage {
                    if store.usageRange.summaryDays == nil || !report.daily.isEmpty {
                        DesktopUsageTrend(report: report, range: store.usageRange).id(store.usageRange)
                    }
                    modelSection(report)
                }
                if !store.needsReconnect && (store.usage != nil || store.busyUsage || store.usageMessage == nil) {
                    DesktopSyncLine(store: store, scope: .usage)
                }
            }
        }
    }

    private var rangeControl: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                rangeText.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                rangePicker
            }
            VStack(alignment: .leading, spacing: 7) {
                rangePicker
                rangeText
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
    }

    private var rangeText: some View {
        Group {
            if let dates = store.usageRange.desktopDates(for: store.usage) {
                Text(dates)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(DesktopPalette.ink)
                    .monospacedDigit()
            }
        }
    }

    private var rangePicker: some View {
        Picker("用量时间范围", selection: Binding(get: { store.usageRange }, set: { store.showUsage(range: $0) })) {
            ForEach(UsageRange.allCases, id: \.self) { range in
                Text(range.desktopTitle).tag(range)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 288)
        .accessibilityLabel("用量时间范围")
    }

    private var heatmap: some View {
        let span = Binding(get: { store.usageCalendarSpan }, set: { store.showUsageCalendar(span: $0) })
        return DesktopUsageHeatmap(days: store.usageCalendar, span: span, isLoading: store.busyUsage)
    }

    private func summary(_ report: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            summaryMetrics(report)
            if store.usageRange.summaryDays != nil && report.summaryIsPartial {
                DesktopRecordedDatesNote()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
        .desktopCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("用量摘要")
    }

    private func summaryMetrics(_ report: UsageReport) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                totalCost(report).frame(minWidth: 112)
                Divider().overlay { DesktopPalette.border }
                totalCalls(report).frame(minWidth: 82)
                Divider().overlay { DesktopPalette.border }
                totalTokens(report).frame(minWidth: 98)
                Divider().overlay { DesktopPalette.border }
                cacheRate(report).frame(minWidth: 113)
            }
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    totalCost(report)
                    Divider().overlay { DesktopPalette.border }
                    totalCalls(report)
                }
                Divider().overlay { DesktopPalette.border }
                HStack(spacing: 0) {
                    totalTokens(report)
                    Divider().overlay { DesktopPalette.border }
                    cacheRate(report)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }

    private func totalCost(_ report: UsageReport) -> some View {
        DesktopUsageStat(title: "消费金额", value: formatUSD(report.cost),
                         foot: report.cost == nil ? nil : report.costScope?.desktopFoot ?? "USD")
    }

    private func totalCalls(_ report: UsageReport) -> some View {
        DesktopUsageStat(title: "请求数", value: desktopCount(report.calls), foot: report.callsScope?.desktopFoot)
    }

    private func totalTokens(_ report: UsageReport) -> some View {
        let amount = report.tokens.map { "\(desktopCount($0)) Tokens" } ?? "Token 总量未知"
        let detail = [amount, report.tokensScope?.desktopFoot].compactMap { $0 }.joined(separator: "，")
        return DesktopUsageStat(title: "Tokens", value: formatTokens(report.tokens), foot: report.tokensScope?.desktopFoot)
            .help(detail)
            .accessibilityValue(detail)
    }

    private func cacheRate(_ report: UsageReport) -> some View {
        let rate = report.cacheRate.map {
            $0.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US"))) + "%"
        }
        return DesktopUsageStat(title: "缓存命中率", value: rate ?? "—",
                                foot: rate.map { _ in report.cacheIsSampled ? "按日志样本配对计量" : "按已计量输入 Token" })
    }

    private func modelSection(_ report: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                DesktopSectionTitle(title: "按模型")
                Spacer()
                if let scope = report.modelScope, let label = scope.desktopFoot {
                    Text(label).font(.caption).foregroundStyle(DesktopPalette.mutedInk)
                } else if store.usageRange.summaryDays != nil && report.summaryIsPartial {
                    DesktopRecordedDatesNote()
                } else {
                    Text("全部 API Key").font(.caption).foregroundStyle(DesktopPalette.mutedInk)
                }
            }
            if report.models.isEmpty {
                Text(report.emptyModelsText)
                    .font(.callout)
                    .foregroundStyle(DesktopPalette.mutedInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(15)
                    .desktopCard()
            } else {
                DesktopModelTable(models: report.models)
            }
        }
    }
}

extension UsageRange {
    var desktopTitle: String {
        switch self {
        case .last24Hours: "近24小时"
        case .today: "今天"
        case .yesterday: "昨天"
        case .last7Days: "近7天"
        case .last30Days: "近30天"
        }
    }

    func desktopDates(for report: UsageReport?) -> String? {
        if self == .last24Hours {
            guard let start = report?.intervalStart, let end = report?.intervalEnd else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: UsagePeriod.timeZone)
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return "\(formatter.string(from: start)) 至 \(formatter.string(from: end))"
        }
        guard let start = report?.daily.first?.id, let end = report?.daily.last?.id else { return nil }
        return start == end ? start : "\(start) 至 \(end)"
    }
}

extension UsageMeasurementScope {
    var desktopFoot: String? {
        switch self {
        case .window: nil
        case .consumptionLogs: "窗口内消费日志"
        case .observed: "已记录小计（至少）"
        case .completeHours: "完整小时小计（至少）"
        }
    }
}

struct DesktopRecordedDatesNote: View {
    var body: some View {
        Text("仅含有记录的日期")
            .font(.caption)
            .foregroundStyle(DesktopPalette.mutedInk)
            .accessibilityLabel("仅统计有记录的日期，其余日期的用量未知。")
    }
}

extension UsageReport {
    var emptyModelsText: String {
        guard calls == 0 else { return "暂无按模型统计。" }
        return summaryIsPartial ? "有记录的日期没有模型请求。" : "此时间段没有模型请求。"
    }
}

private struct DesktopUsageStat: View {
    let title: String
    let value: String
    var foot: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(DesktopPalette.mutedInk)
            Text(value).font(.system(size: 24, weight: .semibold)).monospacedDigit()
                .foregroundStyle(DesktopPalette.ink)
                .lineLimit(1).minimumScaleFactor(0.56)
            if let foot { Text(foot).font(.caption2).foregroundStyle(DesktopPalette.mutedInk) }
        }
        .frame(maxWidth: .infinity, minHeight: 69, alignment: .topLeading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

private struct DesktopModelTable: View {
    let models: [ModelUsage]

    var body: some View {
        LazyVStack(spacing: 0) {
            modelLine("模型", "请求数", "Tokens", "消费")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesktopPalette.mutedInk)
                .background(DesktopPalette.tableHeader)
                .accessibilityHidden(true)
            ForEach(models) { model in
                Divider().overlay { DesktopPalette.border }
                modelLine(model.id, desktopCount(model.calls), formatTokens(model.tokens), formatUSD(model.cost))
                    .font(.callout)
                    .foregroundStyle(DesktopPalette.ink)
                    .monospacedDigit()
                    .help("\(model.id) · \(desktopCount(model.tokens)) Tokens")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(model.id)，请求数 \(desktopCount(model.calls))，Tokens \(desktopCount(model.tokens))，消费 \(formatUSD(model.cost))")
            }
        }
        .desktopCard()
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }

    private func modelLine(_ model: String, _ calls: String, _ tokens: String, _ cost: String) -> some View {
        HStack(spacing: 9) {
            Text(model).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array([calls, tokens, cost].enumerated()), id: \.offset) { _, value in
                Text(value).minimumScaleFactor(0.62).frame(width: 71, alignment: .trailing)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 13)
        .frame(height: 32)
    }
}

func desktopShortDate(_ iso: String) -> String {
    String(iso.dropFirst(5)).replacingOccurrences(of: "-", with: "/")
}
