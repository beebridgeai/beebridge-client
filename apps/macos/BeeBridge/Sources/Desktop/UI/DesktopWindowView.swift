import SwiftUI

@MainActor
struct DesktopWindowView: View {
    @ObservedObject var store: DesktopStore
    @StateObject private var updates = ClientUpdateState()

    private var isPresentingSheet: Bool { store.sheet != nil }

    private var canRefreshAccount: Bool {
        store.account != nil && !store.needsReconnect && !store.busyAccount
            && (store.page != .usage || !store.busyUsage)
    }

    private var canRefresh: Bool {
        !isPresentingSheet && !store.credentialsPending && (store.page == .home || canRefreshAccount)
    }

    private var refreshTitle: String {
        switch store.page {
        case .home:
            return store.account == nil || store.needsReconnect ? "重新检测本机工具" : "重新检测本机工具并刷新账户"
        case .usage: return "刷新账户用量"
        case .history: return "刷新账户状态"
        }
    }

    private var accountActionTitle: String {
        if store.needsReconnect { return "重新连接蜂桥账户…" }
        return store.account == nil ? "连接蜂桥账户…" : "管理蜂桥账户…"
    }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 660
            HStack(spacing: 0) {
                desktopSidebar(compact: compact)
                    .disabled(store.credentialsPending)
                    .frame(width: compact ? 59 : (proxy.size.width < 850 ? 154 : 188))
                    .background {
                        DesktopPalette.sidebar
                            .overlay(alignment: .trailing) { DesktopPalette.sidebarBorder.frame(width: 1) }
                            .ignoresSafeArea(.container, edges: .top)
                            .allowsHitTesting(false)
                    }
                VStack(spacing: 0) {
                    scrollContent(padding: proxy.size.width < 780 ? 19 : 32)
                        .disabled(store.credentialsPending)
                    if store.credentialsPending {
                        HStack {
                            Text("完成凭据迁移后即可继续使用蜂桥。")
                            Spacer()
                            Button("迁移到本地文件", action: store.showCredentialMigration)
                                .buttonStyle(DesktopActionStyle(emphasis: .primary))
                        }
                        .padding(14)
                        .background(DesktopPalette.sidebar)
                    }
                    if let notice = store.notice {
                        HStack(spacing: 10) {
                            Image(systemName: "info.circle").accessibilityHidden(true)
                            Text(notice).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                            Button { store.notice = nil } label: {
                                Image(systemName: "xmark").padding(3)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭通知")
                        }
                        .padding(.horizontal, 19)
                        .padding(.vertical, 10)
                        .background(DesktopPalette.sidebar)
                    }
                }
            }
        }
        .background {
            DesktopPalette.canvas
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
        }
        .toolbar {
            if #available(macOS 26, *) {
                ToolbarSpacer(.flexible, placement: .primaryAction)
            } else {
                ToolbarItem(placement: .principal) { Spacer(minLength: 0) }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                ClientUpdateButton(updates: updates, store: store)
                    .disabled(isPresentingSheet || store.credentialsPending)

                Button(action: refresh) {
                    Label(refreshTitle, systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .help(refreshTitle)
                .disabled(!canRefresh)

                Menu {
                    Button(accountActionTitle, action: presentAccount)
                    SettingsLink { Label("设置…", systemImage: "gearshape") }
                    if store.account != nil {
                        Button("查看账户用量") { store.openPage(.usage) }
                            .disabled(store.page == .usage)
                    }
                } label: {
                    Label("账户与设置", systemImage: "ellipsis.circle")
                }
                .help("账户与设置")
                .disabled(isPresentingSheet || store.credentialsPending)
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background {
            UsageRefreshClock(connected: true, initialDelay: 5) { updates.check(manual: false) }
        }
        .sheet(isPresented: Binding(get: { isPresentingSheet }, set: { isPresented in
            if !isPresented && store.sheet != nil {
                if store.sheet == .account && store.authorizingAccount {
                    store.cancelLogin()
                }
                store.dismissSheet()
            }
        })) {
            DesktopSheetContent(store: store)
                .preferredColorScheme(.light)
        }
    }

    private func refresh() {
        guard canRefresh else { return }
        if store.page == .home { store.detect() }
        if canRefreshAccount { store.refresh() }
    }

    private func presentAccount() {
        guard !isPresentingSheet else { return }
        store.sheet = .account
    }

    private func desktopSidebar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                DesktopMark(size: compact ? 33 : 41)
                if !compact {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("BeeBridge")
                            .font(.system(size: 17, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.76)
                        Text("蜂桥桌面端").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
            .padding(.horizontal, 5)
            .padding(.bottom, store.account == nil ? 25 : 10)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("BeeBridge 蜂桥桌面端")

            if store.account != nil {
                DesktopWorkspacePicker(store: store, compact: compact)
                    .padding(.horizontal, 5)
                    .padding(.bottom, 14)
            }

            VStack(spacing: 5) {
                ForEach(DesktopPage.allCases, id: \.rawValue) { page in
                    sidebarButton(page, compact: compact)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("主导航")
            Spacer(minLength: 14)
            DesktopPalette.sidebarBorder.frame(height: 1)
                .padding(.bottom, 9)
                .accessibilityHidden(true)
            Button(action: presentAccount) {
                HStack(spacing: 8) {
                    DesktopAvatar(name: store.account?.name, size: 30)
                    if !compact {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.account?.displayName ?? "连接账户")
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Text(store.needsReconnect ? "需要重新连接" : store.account == nil ? "尚未连接" : "蜂桥账户")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.account == nil ? "连接蜂桥账户" : "查看蜂桥账户")
            .help(store.account?.displayName ?? "连接蜂桥账户")
        }
        .padding(.horizontal, 10)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private func sidebarButton(_ page: DesktopPage, compact: Bool) -> some View {
        let selected = store.page == page
        return Button {
            store.openPage(page)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 18)
                if !compact { Text(page.title).lineLimit(1) }
            }
            .font(.callout.weight(selected ? .semibold : .medium))
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
            .padding(.horizontal, compact ? 0 : 10)
            .frame(height: 36)
            .foregroundStyle(selected ? DesktopPalette.sidebarSelectionInk : DesktopPalette.sidebarInk)
            .background(selected ? DesktopPalette.goldSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? DesktopPalette.sidebarSelectionBorder : .clear, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(page.shortcut, modifiers: .command)
        .accessibilityLabel(page.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(page.title)
    }

    private func scrollContent(padding: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Group {
                    DesktopWorkspaceFeedback(store: store)
                    switch store.page {
                    case .home: DesktopHomeView(store: store)
                    case .usage:
                        Group {
                            if let workspace = store.workspace.active {
                                DesktopWorkUsageView(store: store, snapshot: workspace)
                            } else {
                                DesktopUsageView(store: store)
                            }
                        }
                        .background {
                            UsageRefreshClock(connected: store.account != nil && !store.needsReconnect,
                                              refresh: store.autoRefreshUsage)
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    case .history: DesktopHistoryView(store: store)
                    }
                }
                .frame(maxWidth: 1110, alignment: .leading)
                .padding(.horizontal, padding)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .id("page-top")
            }
            .onChange(of: store.page) { _, _ in
                proxy.scrollTo("page-top", anchor: .top)
            }
        }
    }
}

@MainActor
struct DesktopConnectCard: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        DesktopEmptyCard(title: "连接蜂桥账户", message: "授权后可查看余额、消费和请求数。", symbol: "wallet.bifold") {
            Button {
                store.sheet = .account
            } label: {
                Label("连接账户", systemImage: "arrow.right")
            }
            .buttonStyle(DesktopActionStyle(emphasis: .primary))
        }
    }
}

@MainActor
private struct DesktopHomeView: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            DesktopHeading(title: "连接中心", subtitle: "安装本机工具，管理蜂桥模型配置。")
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DesktopSectionTitle(title: "本机工具")
                    Spacer(minLength: 4)
                    HStack(spacing: 5) {
                        Circle().fill(DesktopPalette.goldBarSelected).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text("3 项工具 · \(store.configuredDesktopCount) 项已配置蜂桥")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 0) {
                    ForEach(ClientTool.allCases) { tool in
                        if tool != ClientTool.allCases.first { Divider() }
                        DesktopToolRow(store: store, tool: tool)
                    }
                    Divider()
                    WorkBuddyRow(store: store)
                }
                .padding(.horizontal, 15)
                .desktopCard()
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    DesktopSectionTitle(title: store.workspace.active == nil ? "账户概览" : "工作账户概览")
                    Spacer()
                    if store.account != nil {
                        Button { store.openPage(.usage) } label: {
                            Label("查看用量", systemImage: "arrow.right")
                        }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DesktopPalette.accentInk)
                    }
                }
                if let account = store.account {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 13) {
                            wallet(account).frame(minWidth: 225)
                            spendCard.frame(minWidth: 216)
                        }
                        VStack(spacing: 11) {
                            wallet(account)
                            spendCard
                        }
                    }
                    if let workspace = store.workspace.active {
                        if let balance = workspace.summary.balanceUSD?.decimal, balance <= 0 {
                            DesktopInlineNotice(text: "工作钱包余额不足，请联系企业管理员拨款。")
                        }
                        Label("\(store.workspace.stale ? "上次同步" : "已同步") · \(desktopSyncTime(workspace.updatedAt))",
                              systemImage: store.workspace.stale ? "clock" : "checkmark.circle")
                            .font(.caption2).foregroundStyle(DesktopPalette.mutedInk)
                    } else {
                        DesktopSyncLine(store: store, scope: .account)
                    }
                } else {
                    DesktopConnectCard(store: store)
                    if let message = store.accountMessage { DesktopInlineNotice(text: message) }
                }
            }
        }
    }

    private func wallet(_ account: DesktopAccountInfo) -> some View {
        let balance: Decimal? = store.workspace.active == nil ? account.balance : store.workspace.active?.summary.balanceUSD?.decimal
        return VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("钱包余额").foregroundStyle(DesktopPalette.walletLabel)
            } icon: {
                Image(systemName: "wallet.bifold").foregroundStyle(DesktopPalette.walletIcon)
            }
            .font(.callout.weight(.semibold))
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(formatUSD(balance)).font(.system(size: 35, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.67)
                if balance != nil {
                    Text("USD").font(.caption2.weight(.semibold)).foregroundStyle(DesktopPalette.walletCurrency)
                }
            }
            Text(store.workspace.membership.map { "\($0.name)工作钱包" } ?? "蜂桥个人钱包").font(.caption).foregroundStyle(DesktopPalette.walletCaption)
        }
        .padding(17)
        .foregroundStyle(DesktopPalette.walletInk)
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .leading)
        .background {
            GeometryReader { proxy in
                let artworkWidth = min(proxy.size.width * 0.66, proxy.size.height * 2.07)
                DesktopWalletArt().frame(width: artworkWidth).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .background { DesktopWalletBackground() }
        }
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .strokeBorder(DesktopPalette.walletBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var spendCard: some View {
        if let workspace = store.workspace.active {
            VStack(alignment: .leading, spacing: 7) {
                Text("\(workspace.range.title)消费").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Text(formatUSD(workspace.summary.spendUSD?.decimal)).font(.system(size: 29, weight: .semibold)).monospacedDigit()
                Text("\(workspace.summary.requests) 次请求").font(.caption).foregroundStyle(.secondary)
            }
            .padding(17)
            .frame(maxWidth: .infinity, minHeight: 128, alignment: .leading)
            .desktopCard()
            .accessibilityElement(children: .combine)
        } else {
            personalSpendCard
        }
    }

    private var personalSpendCard: some View {
        let report = store.overview
        let days = report?.daily ?? []
        return HStack(alignment: .bottom, spacing: 7) {
            VStack(alignment: .leading, spacing: 7) {
                Text("近 7 天消费").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Text(formatUSD(report?.cost)).font(.system(size: 29, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.65)
                if let note = report?.overviewSpendNote {
                    Text(note).font(.caption).foregroundStyle(DesktopPalette.mutedInk)
                }
                Text("今日 \(formatUSD(days.last?.cost))").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if days.contains(where: { $0.cost != nil }) {
                SpendSparkline(days: days)
                    .frame(width: 75, height: 48)
            }
        }
        .padding(17)
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .leading)
        .desktopCard()
        .accessibilityElement(children: .combine)
        .help(report.map { "用量同步于 \(desktopSyncTime($0.updatedAt))" } ?? "尚未同步用量")
        .overlay(alignment: .topTrailing) {
            if let report, report.isStale || store.needsReconnect {
                Label("上次同步", systemImage: "clock")
                    .font(.caption2)
                    .foregroundStyle(DesktopPalette.accentInk)
                    .padding(7)
                    .help(desktopSyncTime(report.updatedAt))
                    .accessibilityLabel("上次同步 \(desktopSyncTime(report.updatedAt))")
            }
        }
    }
}

extension UsageReport {
    var overviewSpendNote: String? {
        guard cost != nil else { return nil }
        return costScope == .observed ? "已记录小计" : costScope?.desktopFoot
    }
}

private struct SpendSparkline: View {
    let days: [UsageDay]

    var body: some View {
        GeometryReader { proxy in
            let peak = max(days.compactMap(\.cost).max() ?? .zero, Decimal(1) / 1_000)
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(days) { day in
                    let ratio = NSDecimalNumber(decimal: (day.cost ?? 0) / peak).doubleValue
                    let fill = day.id == days.last?.id ? AnyShapeStyle(DesktopPalette.goldBarSelected)
                        : AnyShapeStyle(DesktopPalette.overviewBar)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(fill)
                        .frame(height: day.cost == nil ? 0 : max(2, min(1, ratio) * proxy.size.height))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityHidden(true)
    }
}

@MainActor
struct DesktopSyncLine: View {
    enum Scope { case account, usage }
    @ObservedObject var store: DesktopStore
    let scope: Scope

    var body: some View {
        let usage = scope == .usage
        let busy = usage ? store.busyUsage : store.busyAccount
        let updatedAt = usage ? store.usage?.updatedAt : store.account?.updatedAt
        let message = usage ? store.usageMessage : store.accountMessage
        let stale = store.needsReconnect || (usage ? store.usage?.isStale == true || message != nil : message != nil)
        let timestamp = updatedAt.flatMap { $0 == .distantPast ? nil : desktopSyncTime($0) }
        let label = if busy {
            "正在同步"
        } else if stale {
            timestamp == nil ? "同步失败" : "显示上次同步的数据"
        } else {
            timestamp == nil ? "尚未同步" : "已同步"
        }

        VStack(alignment: .trailing, spacing: 4) {
            Label(timestamp.map { "\(label) · \($0)" } ?? label,
                  systemImage: stale ? "exclamationmark.triangle" : "icloud")
                .foregroundStyle(stale ? DesktopPalette.accentInk : Color.secondary)
            if let message, message != "显示上次同步的数据。" {
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
            if store.needsReconnect {
                Button { store.sheet = .account } label: {
                    Label("重新连接", systemImage: "person.crop.circle.badge.exclamationmark")
                }
                .buttonStyle(.plain)
                .disabled(store.busyAccount)
                .accessibilityLabel("重新连接蜂桥账户")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .font(.caption)
    }
}

@MainActor
private struct DesktopHistoryView: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            DesktopHeading(title: "切换记录", subtitle: "查看这台 Mac 的服务配置变更。")
            if store.history.isEmpty {
                DesktopEmptyCard(title: "还没有切换记录", message: "切换服务后，可在这里查看变更。", symbol: "clock.arrow.circlepath") {
                    Button("前往连接中心") { store.openPage(.home) }
                        .buttonStyle(DesktopActionStyle())
                }
            } else {
                let entries = store.history.sorted { $0.date > $1.date }
                Text("\(entries.count) 条记录").font(.callout).foregroundStyle(.secondary)
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { event in
                        if event.id != entries.first?.id { Divider() }
                        historyRow(event)
                    }
                }
                .padding(.horizontal, 15)
                .desktopCard()
            }
        }
    }

    private func historyRow(_ event: DesktopEvent) -> some View {
        HStack(alignment: .top, spacing: 11) {
            DesktopMark(tool: event.tool, size: 32)
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        actionLabel(event).fixedSize()
                        Spacer(minLength: 12)
                        timestamp(event).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        actionLabel(event)
                        timestamp(event)
                    }
                }
                if !event.detail.isEmpty {
                    Text(event.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func actionLabel(_ event: DesktopEvent) -> some View {
        HStack(spacing: 7) {
            Text(event.tool.configurationName).font(.headline)
            Text(event.from.desktopLabel).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").font(.caption2).accessibilityHidden(true)
            Text(event.to.desktopLabel).fontWeight(.medium)
        }
        .font(.callout)
        .accessibilityLabel("\(event.tool.configurationName) 从\(event.from.desktopLabel)切换到\(event.to.desktopLabel)")
    }

    private func timestamp(_ event: DesktopEvent) -> some View {
        Text(desktopSyncTime(event.date)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }
}
