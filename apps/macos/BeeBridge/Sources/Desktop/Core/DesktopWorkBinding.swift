import Foundation

struct DesktopWorkBinding {
    enum Phase: Equatable {
        case loading, choosing, authorizing, reviewing, applying, complete
    }

    let tool: ClientTool
    let membership: WorkspaceMembership
    var keyList = WorkspaceKeys(items: [], defaultState: nil, defaultGroup: nil)
    var needsKeyReload = false
    var createdDefaultKey = false
    var manualKeyDisplayed = false
    var attemptedSave = false
    var selectedKeyID: UUID?
    var phase: Phase = .loading
    var models: [String] = []
    var model = ""
    var inheritedCodexModel: String?
    var alias = ""
    var message: String?
    var useManualImport = false
    var allowsManualImport = false
    var profileExported = false
    var routeLabel: String?

    var keys: [WorkspaceKey] { keyList.items }
    var key: WorkspaceKey? { keys.first { $0.uuid == selectedKeyID } }
    var source: WorkKeySource? {
        guard !needsKeyReload else { return nil }
        if let key { return .existing(key) }
        return keyList.canCreateDefault ? .createDefault : nil
    }

    var wallet: String { "\(membership.name)工作钱包" }

    var modelCompatibilityMessage: String? {
        let effective = model.isEmpty ? inheritedCodexModel : model
        guard let effective, !models.contains(effective) else { return nil }
        if model.isEmpty, inheritedCodexModel != nil {
            return "此工作 Key 的模型目录未确认当前 Codex 顶层模型。请选择已核验的模型后再保存。"
        }
        return "此工作 Key 的模型目录未确认正在使用的模型。请选择模型，或使用自动设置。"
    }

    var advancedModel: ClaudeDesktopGateway.Model? {
        model.isEmpty ? nil : .init(name: model, behavesAs: alias.isEmpty ? nil : alias)
    }
}
