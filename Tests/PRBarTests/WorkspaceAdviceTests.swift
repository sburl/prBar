import XCTest
@testable import PRBarCore

/// Runs real Git, but only in throwaway repositories under the temporary directory.
final class WorkspaceAdviceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testFindsNoncurrentStaleAndGoneBranchesButNotDefaultOrRecent() async throws {
        let repo = try await makeRepo("app")
        try await git(repo, "update-ref", "refs/remotes/origin/main", "main")
        try await git(repo, "branch", "published")
        try await git(repo, "checkout", "-q", "-b", "unpublished")
        try await commit(repo, daysAgo: 30)
        try await git(repo, "checkout", "-q", "-b", "recent")
        try await commit(repo, daysAgo: 29)
        try await git(repo, "branch", "gone")
        try await git(repo, "config", "branch.gone.remote", "origin")
        try await git(repo, "config", "branch.gone.merge", "refs/heads/gone")
        try await git(repo, "checkout", "-q", "main")

        let advice = try await advise()
        XCTAssertEqual(advice.items.map(\.title), ["owner/app: gone", "owner/app: published", "owner/app: unpublished"])
        XCTAssertTrue(advice.items.allSatisfy { $0.kind == .branch })
        XCTAssertTrue(advice.items[0].facts.contains("Upstream no longer exists locally"))
        XCTAssertTrue(advice.items[1].facts.contains("All commits on a known remote branch"))
        XCTAssertTrue(advice.items[2].facts.contains("1 commit not on any known remote branch"))
        XCTAssertTrue(advice.items[2].facts.contains("No upstream"))
        XCTAssertEqual(advice.notes, [])
    }

    func testWorktreesAreNotDuplicatesAndKeepDirtyLockedAndMissingState() async throws {
        let repo = try await makeRepo("app")
        try await git(repo, "worktree", "add", "-q", "-b", "dirty", root.appendingPathComponent("dirty").path)
        try Data("x".utf8).write(to: root.appendingPathComponent("dirty/new.txt"))
        try await git(repo, "worktree", "lock", root.appendingPathComponent("dirty").path)
        // Not a direct child of the workspace, so the dashboard has no row for it.
        let nested = root.appendingPathComponent("elsewhere/nested")
        try await git(repo, "worktree", "add", "-q", "--detach", nested.path)
        let missing = root.appendingPathComponent("missing")
        try await git(repo, "worktree", "add", "-q", "-b", "missing", missing.path)
        try FileManager.default.removeItem(at: missing)

        let items = try await advise().items
        XCTAssertEqual(items.map(\.title), ["owner/app: dirty", "owner/app: missing", "owner/app: nested"])
        XCTAssertTrue(items.allSatisfy { $0.kind == .worktree })
        XCTAssertTrue(items[0].facts.contains("1 changed file"))
        XCTAssertTrue(items[0].facts.contains("Locked"))
        XCTAssertTrue(items[1].facts.contains("Folder is missing"))
        XCTAssertTrue(items[2].facts.contains("Detached HEAD"))
        XCTAssertTrue(items[2].facts.contains("No changed files"))
    }

    func testGroupsPrimaryClonesByOriginIgnoringCase() async throws {
        let first = try await makeRepo("one", origin: "git@github.com:Owner/App.git")
        _ = try await makeRepo("two", origin: "https://github.com/owner/app")
        _ = try await makeRepo("other", origin: "https://github.com/owner/other")
        _ = try await makeRepo("local-a", origin: nil)
        _ = try await makeRepo("local-b", origin: nil)
        try await git(first, "worktree", "add", "-q", "-b", "linked", root.appendingPathComponent("linked").path)
        try Data("x".utf8).write(to: first.appendingPathComponent("new.txt"))
        try await git(first, "stash", "-q", "-u")

        let duplicates = try await advise().items.filter { $0.kind == .duplicate }
        XCTAssertEqual(duplicates.count, 1)
        XCTAssertEqual(duplicates.first?.folders.map(\.lastPathComponent), ["one", "two"])
        let facts = try XCTUnwrap(duplicates.first?.facts.first)
        for expected in ["No changed files", "1 commit not on", "has stashes", "1 linked worktree"] {
            XCTAssertTrue(facts.contains(expected), facts)
        }
    }

    func testReportsUnreadableStateAsUnknown() async throws {
        let repo = try await makeRepo("app")
        try await git(repo, "branch", "old")
        try await git(repo, "worktree", "add", "-q", "-b", "linked", root.appendingPathComponent("linked").path)
        let rows = try await WorktreeCounter().dashboardRows(at: root).map {
            WorkspaceRow(id: $0.id, checkout: $0.checkout, status: nil, error: "failed")
        }
        let broken = WorkspaceRow(id: root.appendingPathComponent("broken"), checkout: nil, status: nil, error: "failed")
        let counter = WorktreeCounter(runner: FailingRunner(commands: ["rev-list", "status"]))
        let advice = try await counter.advice(for: rows + [broken], now: now)
        XCTAssertEqual(advice.items.map(\.kind), [.worktree, .branch])
        XCTAssertTrue(advice.items.allSatisfy { $0.facts.contains("Unpublished commits unknown") })
        XCTAssertTrue(advice.items[0].facts.contains("File changes unknown"))
        XCTAssertEqual(advice.notes, ["Could not inspect broken."])

        let unreadable = WorktreeCounter(runner: FailingRunner(commands: ["for-each-ref"]))
        let partial = try await unreadable.advice(for: rows, now: now)
        XCTAssertEqual(partial.items.count, 0)
        XCTAssertEqual(partial.notes.count, 1)
    }

    private func advise() async throws -> WorkspaceAdvice {
        let counter = WorktreeCounter()
        return try await counter.advice(for: counter.dashboardRows(at: root), now: now)
    }

    private func makeRepo(
        _ name: String, origin: String? = "https://github.com/owner/app"
    ) async throws -> URL {
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git(repo, "init", "-q", "-b", "main")
        if let origin { try await git(repo, "remote", "add", "origin", origin) }
        try await commit(repo, daysAgo: 60)
        return repo
    }

    private func commit(_ repo: URL, daysAgo: Double) async throws {
        try await run(repo, ["commit", "-q", "--allow-empty", "-m", "test"], date: now.addingTimeInterval(-daysAgo * 86400))
    }

    private func git(_ repo: URL, _ arguments: String...) async throws {
        try await run(repo, arguments, date: now)
    }

    private func run(_ repo: URL, _ arguments: [String], date: Date) async throws {
        let stamp = "\(Int(date.timeIntervalSince1970)) +0000"
        let result = try await FoundationProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repo.path] + arguments,
            environment: [
                "PATH": "/usr/bin:/bin", "HOME": root.path,
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp,
            ]
        )
        guard result.exitCode == 0 else {
            throw PRBarConfigError.unreadable("git \(arguments) failed: \(result.stderrString)")
        }
    }
}

private struct FailingRunner: ProcessRunning {
    let commands: Set<String>

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        if !commands.isDisjoint(with: arguments) {
            return ProcessResult(exitCode: 128, stdout: Data(), stderr: Data())
        }
        return try await FoundationProcessRunner().run(
            executable: executable, arguments: arguments, environment: environment
        )
    }
}
