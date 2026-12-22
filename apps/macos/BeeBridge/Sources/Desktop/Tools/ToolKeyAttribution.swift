import Foundation

struct ToolKeyAttribution: Codable, Equatable, Sendable {
    enum Reference: Codable, Equatable, Sendable {
        case personal(id: Int64)
        case workspace(tenantID: UUID, memberID: UUID, workUserID: String, keyID: UUID)
    }

    let accountID: Int64
    let reference: Reference
    let name: String
    let masked: String
    let workspaceName: String?

    static func personal(accountID: Int64, key: DesktopKey, excluding secret: String) -> Self {
        let name = ClaudeDesktopGateway.displayable(key.name) && !key.name.contains(secret)
            && !key.name.contains(secret.dropFirst(3)) ? key.name : ""
        return .init(accountID: accountID, reference: .personal(id: key.id), name: name,
                     masked: key.masked.contains("****") ? key.masked : "****", workspaceName: nil)
    }

    static func work(accountID: Int64, membership: WorkspaceMembership, key: WorkspaceKey) -> Self {
        .init(accountID: accountID, reference: .workspace(tenantID: membership.tenantID, memberID: membership.memberID,
                                                         workUserID: membership.workUserID, keyID: key.uuid),
              name: key.name, masked: key.maskedKey, workspaceName: membership.name)
    }

    var isWork: Bool {
        if case .workspace = reference { return true }
        return false
    }

    var spaceTitle: String { workspaceName ?? "个人空间" }
    var walletTitle: String { workspaceName.map { "\($0)工作钱包" } ?? "个人钱包" }

    func belongs(to membership: WorkspaceMembership) -> Bool {
        guard case .workspace(let tenantID, let memberID, let workUserID, _) = reference else { return false }
        return membership.tenantID == tenantID && membership.memberID == memberID && membership.workUserID == workUserID
    }

    func isSafe(for owner: Int64?, excluding key: String) -> Bool {
        guard accountID == owner, accountID > 0, masked.contains("****"),
              [name, masked, workspaceName ?? ""].allSatisfy({
                  ($0.isEmpty || WorkspaceWire.isLabel($0)) && !$0.contains(key)
                      && !(key.hasPrefix("sk-") && key.count > 9 && $0.contains(key.dropFirst(3)))
              }) else { return false }
        switch reference {
        case .personal(let id): return id > 0 && workspaceName == nil
        case .workspace(_, _, let workUserID, _): return WorkspaceWire.positiveID(workUserID) && workspaceName?.isEmpty == false
        }
    }
}
