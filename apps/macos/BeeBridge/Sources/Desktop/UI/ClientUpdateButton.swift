import SwiftUI

@MainActor
final class ClientUpdateState: ObservableObject {
    @Published private(set) var release: ClientRelease?
    @Published private(set) var checking = false
    @Published private(set) var highlighted = false
    @Published var showDetails = false
    @Published private(set) var latest = false
    let current: ClientVersion?
    private let service: ClientReleaseService
    private let defaults: UserDefaults
    private var schedule: ClientUpdateSchedule
    private var requestID: UUID?
    private var knownCurrent = false
    private var terminateAfterDismissal: (@MainActor () -> Void)?

    init(current: ClientVersion? = .read(.main), service: ClientReleaseService = .init(),
         defaults: UserDefaults = .standard) {
        self.current = current
        self.service = service
        self.defaults = defaults
        schedule = .init(lastAttempt: defaults.object(forKey: "updates.attempt") as? Date,
                         retryAfter: defaults.object(forKey: "updates.retry") as? Date,
                         deferredTag: defaults.string(forKey: "updates.deferTag"),
                         deferredUntil: defaults.object(forKey: "updates.deferUntil") as? Date)
    }

    func remindLater() {
        schedule.deferredTag = release?.version.tag
        schedule.deferredUntil = Date().addingTimeInterval(86400)
        defaults.set(schedule.deferredTag, forKey: "updates.deferTag")
        defaults.set(schedule.deferredUntil, forKey: "updates.deferUntil")
        highlighted = false
        showDetails = false
    }

    // AppKit blocks termination while the update sheet is still attached.
    func replacementLaunched(terminate: @escaping @MainActor () -> Void) {
        terminateAfterDismissal = terminate
        showDetails = false
    }

    func detailsDismissed() {
        guard let terminate = terminateAfterDismissal else { return }
        terminateAfterDismissal = nil
        release = nil
        highlighted = false
        terminate()
    }

    func check(manual: Bool) {
        guard let current, !checking, !showDetails, terminateAfterDismissal == nil else { return }
        let now = Date()
        highlighted = release.map { !schedule.muted($0.version.tag, at: now) } ?? false
        if manual, highlighted, !schedule.due(at: now, manual: false) {
            showDetails = true
            return
        }
        guard schedule.due(at: now, manual: manual) else {
            if manual, release != nil { showDetails = true }
            if manual, knownCurrent { showCurrent() }
            return
        }
        schedule.lastAttempt = now
        defaults.set(now, forKey: "updates.attempt")
        let id = UUID()
        requestID = id
        checking = true
        latest = false
        Task { [weak self, service] in
            let result: Result<ClientRelease?, Error>
            do { result = .success(try await service.fetch()) }
            catch { result = .failure(error) }
            guard let self, self.requestID == id else { return }
            self.checking = false
            switch result {
            case let .success(candidate):
                self.release = candidate.flatMap { $0.version > current ? $0 : nil }
                self.highlighted = self.release.map { !self.schedule.muted($0.version.tag, at: Date()) } ?? false
                self.knownCurrent = candidate != nil && self.release == nil
                if manual, self.release != nil { self.showDetails = true }
                if manual, self.knownCurrent { self.showCurrent() }
            case let .failure(error):
                self.knownCurrent = false
                self.release = nil
                self.highlighted = false
                if let throttle = error as? ClientReleaseService.Throttled {
                    self.schedule.retryAfter = throttle.until
                    self.defaults.set(throttle.until, forKey: "updates.retry")
                }
            }
        }
    }
    private func showCurrent() {
        latest = true
        let id = UUID()
        requestID = id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.requestID == id { self?.latest = false }
        }
    }
}

struct ClientUpdateButton: View {
    @ObservedObject var updates: ClientUpdateState
    @ObservedObject var store: DesktopStore

    var body: some View {
        let title = updates.highlighted ? "发现新版本" : updates.latest ? "已是最新版本" : "检查更新"
        Button { updates.check(manual: true) } label: {
            HStack(spacing: 5) {
                if updates.checking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.down.circle")
                    Text(title)
                }
            }
            .foregroundStyle(updates.highlighted ? Color(red: 0.55, green: 0.36, blue: 0.05) : Color.secondary)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(updates.highlighted ? Color.yellow.opacity(0.27) : Color.clear, in: Capsule())
        }
        .disabled(updates.checking || updates.current == nil)
        .accessibilityLabel(title)
        .help(title)
        .sheet(isPresented: $updates.showDetails, onDismiss: updates.detailsDismissed) {
            if let release = updates.release {
                ClientUpdateSheet(release: release, updates: updates, store: store)
                    .preferredColorScheme(.light)
            }
        }
    }
}

private struct ClientUpdateSheet: View {
    let release: ClientRelease
    @ObservedObject var updates: ClientUpdateState
    @ObservedObject var store: DesktopStore
    @State private var download: Task<Void, Never>?
    @State private var received: Int64 = 0
    @State private var installing = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("发现新版本").font(.title2.bold())
            Text("当前版本 \(updates.current?.display ?? "—")  →  \(release.version.display)")
            if !release.notes.isEmpty {
                ScrollView { Text(verbatim: release.notes).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 155)
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if download != nil {
                ProgressView(value: Double(received), total: Double(release.size))
                Text(installing ? "正在安装并重新打开蜂桥…" : received == release.size ? "正在校验安装包…" :
                        "正在下载更新  \(received * 100 / release.size)%").font(.callout)
            } else if !store.canInstallClientUpdate {
                Text("请等待当前操作完成后再更新。").foregroundStyle(.secondary)
            }
            HStack {
                Link("查看发行说明和安装包", destination: release.page)
                Spacer()
                if let download {
                    Button("取消下载") { download.cancel() }.disabled(installing)
                } else {
                    Button("稍后再说") { updates.remindLater() }
                    Button("立即更新") { start() }.buttonStyle(DesktopActionStyle(emphasis: .primary))
                        .disabled(!store.canInstallClientUpdate)
                }
            }
        }
        .padding(24).frame(width: 450)
        .interactiveDismissDisabled(download != nil)
        .onDisappear { if !installing { download?.cancel() } }
    }

    private func start() {
        guard download == nil, store.canInstallClientUpdate else { return }
        received = 0
        message = nil
        download = Task { @MainActor in
            defer { download = nil; installing = false }
            do {
                let location = Bundle.main.bundleURL
                let staged = try await ClientUpdateInstaller.prepare(release, destination: location) { progress in
                    Task { @MainActor in received = progress.receivedBytes }
                }
                guard !Task.isCancelled, store.canInstallClientUpdate else {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                    return
                }
                installing = true
                do { try await ClientUpdateInstaller.install(staged, to: location) }
                catch ClientUpdateInstaller.Failure.rollback { throw ClientUpdateInstaller.Failure.rollback }
                catch {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                    throw error
                }
                updates.replacementLaunched {
                    // SwiftUI calls onDismiss just before AppKit finishes detaching the sheet.
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            } catch {
                if !Task.isCancelled { message = "未能完成更新，请重试或前往发行页手动安装。" }
            }
        }
    }
}
