import Charts
import SwiftUI

@MainActor
struct DesktopWorkspacePicker: View {
    @ObservedObject var store: DesktopStore
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var presented = false
    @State private var cursor = 0
    @FocusState private var focused: Bool

    var body: some View {
        if !store.workspace.items.isEmpty {
            Button(action: open) {
                HStack(spacing: 6) {
                    Image(systemName: store.workspace.membership == nil ? "person.crop.circle" : "building.2")
                    if !compact {
                        Text(store.workspace.title).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(DesktopPalette.ink)
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
                .background(DesktopPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopPalette.border, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .disabled(!store.canSelectWorkspace)
            .accessibilityLabel("当前空间，\(store.workspace.title)")
            .accessibilityHint("打开空间选择")
            .accessibilityIdentifier("desktop.workspaces.picker")
            .popover(isPresented: $presented, arrowEdge: .bottom) { choices }
        } else if store.account != nil, !compact {
            Label("个人空间", systemImage: "person.crop.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(DesktopPalette.mutedInk)
                .padding(.vertical, 5)
        }
    }

    private var choices: some View {
        let rows = [nil] + store.workspace.items.map(Optional.some)
        return ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(rows.indices, id: \.self) { index in
                    let membership = rows[index]
                    let selected = membership?.id == store.workspace.membership?.id
                    Button { choose(membership) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: membership == nil ? "person.crop.circle" : "building.2")
                                .foregroundStyle(DesktopPalette.accentInk)
                                .frame(width: 17)
                            Text(membership?.name ?? "个人空间").lineLimit(2)
                            Spacer()
                            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            if cursor == index { RoundedRectangle(cornerRadius: 6).fill(DesktopPalette.goldSoft) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("desktop.workspaces.option.\(membership?.id.uuidString.lowercased() ?? "personal")")
                }
            }
            .padding(8)
        }
        .frame(width: 232, height: CGFloat(min(rows.count, 7) * 33 + 16))
        .background {
            if reduceTransparency || contrast == .increased { DesktopPalette.surface }
            else { Rectangle().fill(.regularMaterial) }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.upArrow) {
            cursor = max(0, cursor - 1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            cursor = min(rows.count - 1, cursor + 1)
            return .handled
        }
        .onKeyPress(.return) {
            choose(rows[min(cursor, rows.count - 1)])
            return .handled
        }
        .onKeyPress(.escape) {
            presented = false
            return .handled
        }
    }

    private func open() {
        cursor = store.workspace.items.firstIndex(where: { $0.id == store.workspace.membership?.id }).map { $0 + 1 } ?? 0
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.31, dampingFraction: 1)) {
            presented = true
        }
    }

    private func choose(_ membership: WorkspaceMembership?) {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.31, dampingFraction: 1)) {
            presented = false
        }
        store.selectWorkspace(membership)
    }
}

@MainActor
struct DesktopWorkspaceFeedback: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        if let target = store.workspace.pending {
            ProgressView("正在读取 \(target.name)…")
                .controlSize(.small)
                .font(.caption)
                .accessibilityIdentifier("desktop.workspaces.pending")
        } else if let message = store.workspace.message {
            HStack(spacing: 8) {
                DesktopInlineNotice(text: message, symbol: store.workspace.failed == nil ? "info.circle" : "exclamationmark.circle")
                if store.workspace.failed != nil {
                    Button("重试", action: store.retryWorkspace)
                        .buttonStyle(DesktopActionStyle())
                }
            }
            .accessibilityIdentifier("desktop.workspaces.status")
        } else if store.workspace.directory != nil, let error = store.workspace.directoryError {
            HStack(spacing: 8) {
                DesktopInlineNotice(text: error.localizedDescription, symbol: "exclamationmark.circle")
                Button("重试", action: store.refreshWorkspaceDirectory)
                    .buttonStyle(DesktopActionStyle())
            }
        }
    }
}

@MainActor
struct DesktopWorkUsageView: View {
    @ObservedObject var store: DesktopStore
    let snapshot: WorkspaceSnapshot

    var body: some View {
        let report = snapshot.summary
        VStack(alignment: .leading, spacing: 17) {
            DesktopHeading(title: "工作用量", subtitle: "\(snapshot.membership.name) · 仅统计本人工作账号 · 北京时间")
            Picker("统计范围", selection: Binding(get: { snapshot.range }, set: {
                store.selectWorkspace(snapshot.membership, range: $0)
            })) {
                ForEach(WorkspaceRange.allCases) { range in Text(range.title).tag(range) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 330)
            .accessibilityIdentifier("desktop.workspaces.usage-period")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    metric("消费", formatUSD(report.spendUSD?.decimal))
                    metric("请求", report.requests)
                }
                VStack(spacing: 12) {
                    metric("消费", formatUSD(report.spendUSD?.decimal))
                    metric("请求", report.requests)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                DesktopSectionTitle(title: "消费趋势")
                if report.series.contains(where: { $0.spendUSD != nil }) {
                    Chart(report.series) { day in
                        if let cost = day.spendUSD?.decimal {
                            BarMark(
                                x: .value("日期", String(day.date.suffix(5))),
                                y: .value("消费 (USD)", NSDecimalNumber(decimal: cost).doubleValue)
                            )
                            .foregroundStyle(DesktopPalette.goldBarSelected)
                            .accessibilityLabel(day.date)
                            .accessibilityValue(formatUSD(cost))
                        }
                    }
                    .chartXScale(domain: report.series.map { String($0.date.suffix(5)) })
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                            AxisGridLine()
                            AxisValueLabel()
                        }
                    }
                    .frame(height: 146)
                    .accessibilityLabel("按日消费趋势")
                } else {
                    Text("暂无可显示的消费数据。").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .desktopCard()
            VStack(alignment: .leading, spacing: 10) {
                DesktopSectionTitle(title: "模型分布")
                if report.models.isEmpty {
                    Text("暂无模型消费。").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(report.models) { item in
                    HStack(spacing: 12) {
                        Text(item.name).lineLimit(2)
                        Spacer(minLength: 6)
                        Text(formatUSD(item.spendUSD?.decimal)).monospacedDigit()
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .desktopCard()
            syncLine
        }
    }

    private var syncLine: some View {
        Label("\(store.workspace.stale ? "上次同步" : "已同步") · \(desktopSyncTime(snapshot.updatedAt))",
              systemImage: store.workspace.stale ? "clock" : "checkmark.circle")
            .font(.caption2)
            .foregroundStyle(DesktopPalette.mutedInk)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold)).monospacedDigit()
        }
        .padding(14)
        .frame(minWidth: 155, maxWidth: .infinity, alignment: .leading)
        .desktopCard()
        .accessibilityElement(children: .combine)
    }
}
