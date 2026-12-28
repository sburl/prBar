import Foundation

public struct WorkspaceRow: Identifiable, Sendable {
    public let id: URL
    public let checkout: WorkspaceCheckout?
    public let status: WorkspaceStatus?
    public let error: String?

    public var key: WorkspaceBranch? {
        guard let repo = checkout?.repository, let branch = checkout?.branch else { return nil }
        if let upstream = status?.upstream, upstream.hasPrefix("origin/") {
            return WorkspaceBranch(repository: repo, branch: String(upstream.dropFirst("origin/".count)))
        }
        return WorkspaceBranch(repository: repo, branch: branch)
    }

    public func matches(_ search: String) -> Bool {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [id.lastPathComponent, checkout?.repository, checkout?.branch]
            .contains { $0?.localizedCaseInsensitiveContains(term) == true }
    }

    public func quietWorktree(at date: Date) -> Bool {
        guard checkout?.isLinked == true, let commit = status?.lastCommit else { return false }
        return date.timeIntervalSince(commit) >= 30 * 86400
    }
}

extension WorktreeCounter {
    /// Limit concurrent disk walks and preserve folder order. One broken checkout
    /// should never prevent the rest of the dashboard from loading.
    public func dashboardRows(at root: URL) async throws -> [WorkspaceRow] {
        let folders = try checkoutFolders(at: root)
        return try await withThrowingTaskGroup(of: WorkspaceRow.self) { group in
            var rows: [WorkspaceRow] = []
            for (index, folder) in folders.enumerated() {
                try Task.checkCancellation()
                if index >= 4, let row = try await group.next() { rows.append(row) }
                group.addTask {
                    var checkout: WorkspaceCheckout?
                    do {
                        checkout = try await self.checkout(at: folder)
                        try Task.checkCancellation()
                        let status = try await self.status(at: folder)
                        return WorkspaceRow(id: folder, checkout: checkout, status: status, error: nil)
                    } catch {
                        try Task.checkCancellation()
                        return WorkspaceRow(id: folder, checkout: checkout, status: nil, error: error.localizedDescription)
                    }
                }
            }
            for try await row in group { rows.append(row) }
            return rows.sorted { $0.id.lastPathComponent.localizedStandardCompare($1.id.lastPathComponent) == .orderedAscending }
        }
    }
}
