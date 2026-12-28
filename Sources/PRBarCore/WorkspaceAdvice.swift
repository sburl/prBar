import Foundation

/// Things worth a human look. Nothing here means a branch or folder is safe to delete.
public struct WorkspaceAdvice: Sendable {
    public enum Kind: CaseIterable, Sendable {
        case branch, worktree, duplicate
    }

    public struct Item: Identifiable, Sendable {
        public let id: String
        public let kind: Kind
        public let title: String
        /// One folder, or every primary clone when `kind` is `duplicate`.
        public let folders: [URL]
        public let facts: [String]
        public let steps: [String]
    }

    public static let staleAge: TimeInterval = 30 * 86400

    public let items: [Item]
    /// What couldn't be inspected, so missing advice isn't mistaken for a clean result.
    public let notes: [String]
}

extension WorktreeCounter {
    /// Reads local Git metadata only. Never fetches, and never changes a repository.
    public func advice(for rows: [WorkspaceRow], now: Date = Date()) async throws -> WorkspaceAdvice {
        var notes: [String] = []
        var statuses: [String: WorkspaceStatus] = [:]
        // Checkouts that share a common Git directory are worktrees of one clone.
        var clones: [String: AdviceClone] = [:]
        for row in rows {
            try Task.checkCancellation()
            if let status = row.status { statuses[Self.path(row.id)] = status }
            guard let checkout = row.checkout,
                  let data = try await adviceGit(
                      at: row.id, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
                  ) else {
                notes.append("Could not inspect \(row.id.lastPathComponent).")
                continue
            }
            var common = String(decoding: data, as: UTF8.self)
            if common.hasSuffix("\n") { common.removeLast() }
            let key = Self.path(URL(fileURLWithPath: common))
            if clones[key] == nil {
                clones[key] = AdviceClone(folder: row.id, repository: checkout.repository)
            }
        }

        let known = statuses
        let ordered = clones.values.sorted { $0.folder.path < $1.folder.path }
        let inspected = try await withThrowingTaskGroup(of: InspectedClone.self) { group in
            var results: [InspectedClone] = []
            for (index, clone) in ordered.enumerated() {
                if index >= 4, let result = try await group.next() { results.append(result) }
                group.addTask { try await self.inspect(clone, statuses: known, now: now) }
            }
            for try await result in group { results.append(result) }
            return results.sorted { $0.primary.path < $1.primary.path }
        }

        var items = inspected.flatMap(\.items)
        notes += inspected.flatMap(\.notes)
        let groups = Dictionary(grouping: inspected.filter { $0.repository != nil }) {
            $0.repository!.lowercased()
        }
        for (repository, copies) in groups where copies.count > 1 {
            var facts: [String] = []
            for copy in copies {
                facts.append("\(copy.primary.path): \(try await cloneSummary(copy, statuses: known))")
            }
            items.append(.init(
                id: "duplicate:\(repository)", kind: .duplicate,
                title: copies[0].repository ?? repository, folders: copies.map(\.primary), facts: facts,
                steps: [
                    "Decide which clone you actually use. Separate clones can be intentional.",
                    "Review changed files, stashes, unpublished commits and linked worktrees in the others.",
                    "Check ignored files such as .env, which are not counted here.",
                ]
            ))
        }
        items.sort { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
        return WorkspaceAdvice(items: items, notes: notes)
    }

    private func inspect(
        _ clone: AdviceClone, statuses: [String: WorkspaceStatus], now: Date
    ) async throws -> InspectedClone {
        var result = InspectedClone(primary: clone.folder, repository: clone.repository)
        guard let listing = try await adviceGit(at: clone.folder, ["worktree", "list", "--porcelain", "-z"]),
              let primary = AdviceWorktree.parse(listing).first else {
            result.notes.append("Could not list worktrees for \(clone.folder.lastPathComponent).")
            return result
        }
        let worktrees = AdviceWorktree.parse(listing)
        result.primary = primary.folder
        result.isDetached = primary.isDetached
        result.linkedCount = worktrees.count - 1

        guard let refs = try await adviceGit(at: clone.folder, [
            "for-each-ref", "--format=" + AdviceBranch.format, "refs/heads",
        ]), let branches = AdviceBranch.parse(refs) else {
            result.notes.append("Could not read branches for \(clone.folder.lastPathComponent).")
            return result
        }
        result.branchCount = branches.count
        let byName = Dictionary(branches.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let label = clone.repository ?? primary.folder.lastPathComponent

        for worktree in worktrees.dropFirst() {
            let branch = worktree.branch.flatMap { byName[$0] }
            let missing = worktree.isPrunable || !FileManager.default.fileExists(atPath: worktree.folder.path)
            let status = missing ? nil : try await adviceStatus(at: worktree.folder, statuses)
            let date = branch?.date ?? status?.lastCommit
            if date == nil && !missing {
                result.notes.append("Could not tell how old the worktree at \(worktree.folder.path) is.")
                continue
            }
            let isOld = date.map { now.timeIntervalSince($0) >= WorkspaceAdvice.staleAge } ?? false
            guard missing || isOld || branch?.isGone == true else { continue }

            let revision = branch.map { "refs/heads/\($0.name)" } ?? (missing ? nil : "HEAD")
            let unpublished: Int?
            if let revision {
                unpublished = try await unpublishedCount(
                    at: missing ? clone.folder : worktree.folder, [revision]
                )
            } else { unpublished = nil }

            var facts = [worktree.branch.map { "Branch \($0)" } ?? "Detached HEAD"]
            facts += Self.ageFacts(date, now: now)
            if let branch { facts.append(branch.upstreamFact) }
            facts.append(missing ? "Folder is missing" : Self.filesFact(status))
            if worktree.isLocked { facts.append("Locked") }
            facts.append(Self.unpublishedFact(unpublished))

            var steps: [String] = []
            if missing {
                steps.append("Check whether the folder was moved or is on a disk that isn't mounted.")
            } else {
                steps += Self.filesSteps(status)
                steps.append("Check ignored files such as .env, which are not counted here.")
            }
            if worktree.isLocked { steps.append("Find out why this worktree was locked.") }
            steps += Self.commitSteps(unpublished)
            result.items.append(.init(
                id: "worktree:\(worktree.folder.path)", kind: .worktree,
                title: "\(label): \(worktree.folder.lastPathComponent)",
                folders: [worktree.folder], facts: facts, steps: steps
            ))
        }

        // Branches in linked worktrees are covered above.
        let linked = Set(worktrees.dropFirst().compactMap(\.branch))
        var protected: Set<String> = ["main", "master"]
        if let head = try await adviceGit(at: clone.folder, [
            "for-each-ref", "--format=%(symref:lstrip=3)", "refs/remotes/origin/HEAD",
        ]) {
            protected.insert(String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for branch in branches where !linked.contains(branch.name) && !protected.contains(branch.name) {
            guard branch.isGone || now.timeIntervalSince(branch.date) >= WorkspaceAdvice.staleAge else { continue }
            let unpublished = try await unpublishedCount(at: clone.folder, ["refs/heads/\(branch.name)"])
            var facts = Self.ageFacts(branch.date, now: now) + [branch.upstreamFact]
            var steps: [String] = []
            if branch.name == primary.branch {
                let status = try await adviceStatus(at: primary.folder, statuses)
                facts += ["Checked out in the primary clone", Self.filesFact(status)]
                steps += Self.filesSteps(status)
            }
            facts.append(Self.unpublishedFact(unpublished))
            steps += Self.commitSteps(unpublished)
            result.items.append(.init(
                id: "branch:\(primary.folder.path):\(branch.name)", kind: .branch,
                title: "\(label): \(branch.name)", folders: [primary.folder], facts: facts, steps: steps
            ))
        }
        return result
    }

    private func cloneSummary(
        _ clone: InspectedClone, statuses: [String: WorkspaceStatus]
    ) async throws -> String {
        var facts = [Self.filesFact(try await adviceStatus(at: clone.primary, statuses))]
        if clone.isDetached { facts.append("detached HEAD") }
        if let count = clone.branchCount {
            let revisions = (count > 0 ? ["--branches"] : []) + (clone.isDetached ? ["HEAD"] : [])
            let unpublished = revisions.isEmpty ? 0 : try await unpublishedCount(at: clone.primary, revisions)
            facts.append(Self.unpublishedFact(unpublished))
        } else {
            facts.append(Self.unpublishedFact(nil))
        }
        let stash = try await adviceGit(at: clone.primary, ["for-each-ref", "--format=%(refname)", "refs/stash"])
        if stash == nil { facts.append("stashes unknown") }
        else if stash?.isEmpty == false { facts.append("has stashes") }
        if let count = clone.linkedCount {
            if count > 0 { facts.append(count == 1 ? "1 linked worktree" : "\(count) linked worktrees") }
        } else { facts.append("linked worktrees unknown") }
        return facts.joined(separator: ", ")
    }

    /// nil means unknown, which must never be shown as zero.
    private func unpublishedCount(at folder: URL, _ revisions: [String]) async throws -> Int? {
        guard let data = try await adviceGit(
            at: folder, ["rev-list", "--count"] + revisions + ["--not", "--remotes", "--"]
        ) else { return nil }
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func adviceStatus(
        at folder: URL, _ statuses: [String: WorkspaceStatus]
    ) async throws -> WorkspaceStatus? {
        if let status = statuses[Self.path(folder)] { return status }
        try Task.checkCancellation()
        return try? await status(at: folder)
    }

    /// nil when Git fails. Throws only when the task is cancelled.
    private func adviceGit(at folder: URL, _ arguments: [String]) async throws -> Data? {
        try Task.checkCancellation()
        let result = try? await runner.run(
            executable: gitURL,
            arguments: ["-C", folder.path, "--no-optional-locks", "-c", "core.fsmonitor=false"] + arguments,
            // A partial clone must not download missing objects either.
            environment: [
                "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C", "GIT_NO_LAZY_FETCH": "1",
            ]
        )
        guard let result, result.exitCode == 0 else { return nil }
        return result.stdout
    }

    private static func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private static func ageFacts(_ date: Date?, now: Date) -> [String] {
        guard let date else { return [] }
        let days = max(0, Int(now.timeIntervalSince(date) / 86400))
        return [days == 1 ? "Last commit 1 day ago" : "Last commit \(days) days ago"]
    }

    private static func filesFact(_ status: WorkspaceStatus?) -> String {
        guard let count = status?.changedFiles else { return "File changes unknown" }
        return count == 0 ? "No changed files" : count == 1 ? "1 changed file" : "\(count) changed files"
    }

    private static func unpublishedFact(_ count: Int?) -> String {
        guard let count else { return "Unpublished commits unknown" }
        return count == 0 ? "All commits on a known remote branch"
            : count == 1 ? "1 commit not on any known remote branch"
            : "\(count) commits not on any known remote branch"
    }

    private static func filesSteps(_ status: WorkspaceStatus?) -> [String] {
        guard let status else { return ["Run git status there, since its file changes could not be read."] }
        return status.changedFiles == 0 ? [] : ["Review the changed files and keep anything you still need."]
    }

    private static func commitSteps(_ unpublished: Int?) -> [String] {
        var steps: [String] = []
        if unpublished == nil {
            steps.append("Check for unpublished commits by hand, since they could not be counted.")
        } else if unpublished != 0 {
            steps.append("Review the unpublished commits. Squash-merged work can also appear here.")
        }
        return steps + ["Fetch, then look for an open or merged pull request before deciding."]
    }
}

private struct AdviceClone: Sendable {
    let folder: URL
    let repository: String?
}

private struct InspectedClone: Sendable {
    var primary: URL
    let repository: String?
    var isDetached = false
    /// nil when unreadable.
    var branchCount: Int?
    var linkedCount: Int?
    var items: [WorkspaceAdvice.Item] = []
    var notes: [String] = []

    init(primary: URL, repository: String?) {
        self.primary = primary
        self.repository = repository
    }
}

private struct AdviceWorktree {
    let folder: URL
    var branch: String?
    var isDetached = false
    var isLocked = false
    var isPrunable = false

    /// Git always lists the primary checkout first.
    static func parse(_ data: Data) -> [AdviceWorktree] {
        String(decoding: data, as: UTF8.self).components(separatedBy: "\0\0").compactMap { record in
            let fields = record.split(separator: "\0")
            guard let first = fields.first, first.hasPrefix("worktree ") else { return nil }
            var worktree = AdviceWorktree(folder: URL(fileURLWithPath: String(first.dropFirst(9))))
            for field in fields.dropFirst() {
                if field.hasPrefix("branch refs/heads/") { worktree.branch = String(field.dropFirst(18)) }
                else if field == "detached" { worktree.isDetached = true }
                else if field == "locked" || field.hasPrefix("locked ") { worktree.isLocked = true }
                else if field == "prunable" || field.hasPrefix("prunable ") { worktree.isPrunable = true }
            }
            return worktree
        }
    }
}

private struct AdviceBranch {
    static let format = "%(refname:lstrip=2)%00%(upstream)%00%(upstream:track,nobracket)%00%(committerdate:unix)"

    let name: String
    let upstream: String
    let isGone: Bool
    let date: Date

    var upstreamFact: String {
        if upstream.isEmpty { return "No upstream" }
        if isGone { return "Upstream no longer exists locally" }
        return upstream.hasPrefix("refs/remotes/") ? "Has a remote upstream" : "Upstream is another local branch"
    }

    /// nil when any record is malformed, so a partial list is never treated as complete.
    static func parse(_ data: Data) -> [AdviceBranch]? {
        var branches: [AdviceBranch] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, let seconds = TimeInterval(fields[3]) else { return nil }
            branches.append(AdviceBranch(
                name: fields[0], upstream: fields[1], isGone: fields[2] == "gone",
                date: Date(timeIntervalSince1970: seconds)
            ))
        }
        return branches
    }
}
