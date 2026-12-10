import Combine
import ServiceManagement

@MainActor
final class DesktopLoginItem: ObservableObject {
    @Published private(set) var status: SMAppService.Status
    @Published private(set) var message: String?

    private let readStatus: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () throws -> Void

    convenience init() {
        let service = SMAppService.mainApp
        self.init(readStatus: { service.status }, register: service.register, unregister: service.unregister)
    }

    init(readStatus: @escaping () -> SMAppService.Status,
         register: @escaping () throws -> Void, unregister: @escaping () throws -> Void) {
        self.readStatus = readStatus
        self.register = register
        self.unregister = unregister
        status = readStatus()
    }

    var isRegistered: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        let current = readStatus()
        guard current != status else { return }
        status = current
        message = nil
    }

    func setRegistered(_ registered: Bool) {
        refresh()
        guard registered != isRegistered else { return }
        message = nil
        do {
            if registered { try register() }
            else { try unregister() }
        } catch {
            // A registration can require approval even when register() throws.
        }
        refresh()
        let confirmed = registered ? isRegistered : status == .notRegistered
        if !confirmed {
            message = registered ? "无法启用开机自启动。请检查系统设置中的登录项。"
                : "无法关闭开机自启动。请在系统设置中检查或移除此登录项。"
        }
    }
}
