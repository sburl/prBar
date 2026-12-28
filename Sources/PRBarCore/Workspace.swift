import Foundation

/// A checkout directly under the requested workspace. Never expose a raw remote URL.
public struct WorkspaceCheckout: Encodable, Sendable {
    public let folder: String
    public let repository: String?
    public let branch: String?
    public let isLinked: Bool
}

extension WorktreeCounter {
    /// Only consult local Git metadata. A sibling worktree can belong to a main
    /// checkout outside this directory, so don't infer its role from its name.
    public func workspace(at root: URL) async throws -> [WorkspaceCheckout] {
        var checkouts: [WorkspaceCheckout] = []
        for folder in try checkoutFolders(at: root) {
            checkouts.append(try await checkout(at: folder))
        }
        return checkouts
    }

    public func checkoutFolders(at root: URL) throws -> [URL] {
        let folders = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        return folders.filter {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git").path)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func checkout(at folder: URL) async throws -> WorkspaceCheckout {
        let result = try await runner.run(
            executable: gitURL,
            arguments: ["-C", folder.path, "worktree", "list", "--porcelain", "-z"],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        )
        guard result.exitCode == 0,
              let info = Self.checkoutInfo(in: result.stdout, for: folder) else {
            throw PRBarConfigError.unreadable("Could not read Git worktree metadata for \(folder.path).")
        }
        let repo = await githubRepo(at: folder)
        return WorkspaceCheckout(
            folder: folder.lastPathComponent, repository: repo?.fullName,
            branch: info.branch, isLinked: info.isLinked
        )
    }

    static func checkoutInfo(in data: Data, for folder: URL) -> (branch: String?, isLinked: Bool)? {
        let path = folder.resolvingSymlinksInPath().path
        let records = String(decoding: data, as: UTF8.self).components(separatedBy: "\0\0")
        for (index, record) in records.enumerated() {
            let fields = record.split(separator: "\0")
            guard let first = fields.first, first.hasPrefix("worktree ") else { continue }
            let url = URL(fileURLWithPath: String(first.dropFirst("worktree ".count)))
            guard url.resolvingSymlinksInPath().path == path else { continue }
            let prefix = "branch refs/heads/"
            let ref = fields.first { $0.hasPrefix(prefix) }
            return (ref.map { String($0.dropFirst(prefix.count)) }, index > 0)
        }
        return nil
    }
}
