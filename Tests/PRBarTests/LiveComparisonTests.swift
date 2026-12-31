import XCTest
@testable import PRBarCore

/// Real Git in throwaway repositories; `gh` is answered from the "remote" one.
final class LiveComparisonTests: XCTestCase {
    func testCountsLocallyWhenLiveCommitIsOnDisk() async throws {
        let (remote, local) = try await makeClone()
        try await commit(remote, "remote")
        try await git(local, "fetch", "-q")
        try await commit(local, "mine 1")
        try await commit(local, "mine 2")
        let gh = FakeGitHub(remote: remote)
        let result = try await compare(local, gh)
        XCTAssertEqual([result.ahead, result.behind], [2, 1])
        XCTAssertEqual(result.base, "origin/main")
        let calls = await gh.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testBridgesUnfetchedCommitsWithoutSendingHead() async throws {
        let (remote, local) = try await makeClone()
        let stale = try await git(local, "rev-parse", "origin/main")
        // One commit exists on both sides, though origin/main hasn't caught up.
        try await commit(local, "shared")
        try await git(remote, "pull", "-q", local.path, "main")
        try await commit(remote, "remote 1")
        try await commit(remote, "remote 2")
        try await commit(local, "mine")
        let gh = FakeGitHub(remote: remote)
        let result = try await compare(local, gh)
        XCTAssertEqual([result.ahead, result.behind], [1, 2])

        let head = try await git(local, "rev-parse", "HEAD")
        let calls = await gh.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertFalse(calls.joined().contains { $0.contains(head) })
        let after = try await git(local, "rev-parse", "origin/main")
        XCTAssertEqual(after, stale)
    }

    func testBridgesForcePushAndPagination() async throws {
        let (remote, local) = try await makeClone()
        try await commit(remote, "dropped")
        try await git(local, "pull", "-q")
        try await git(remote, "reset", "-q", "--hard", "HEAD~1")
        for index in 1...3 { try await commit(remote, "replacement \(index)") }
        try await commit(local, "mine")
        // `dropped` is no longer on the live branch, so it counts as ahead.
        let result = try await compare(local, FakeGitHub(remote: remote, pageSize: 2))
        XCTAssertEqual([result.ahead, result.behind], [2, 3])
    }

    func testChoosesUpstreamThenDefaultBranch() async throws {
        let (remote, local) = try await makeClone()
        try await git(remote, "branch", "team/fix")
        try await git(local, "fetch", "-q")
        try await git(local, "checkout", "-q", "-b", "renamed", "origin/team/fix")
        var result = try await compare(local, FakeGitHub(remote: remote))
        XCTAssertEqual(result.base, "origin/team/fix")

        try await git(local, "checkout", "-q", "-b", "untracked", "--no-track")
        try await commit(local, "mine")
        result = try await compare(local, FakeGitHub(remote: remote))
        XCTAssertEqual(result.base, "origin/main")
        XCTAssertEqual([result.ahead, result.behind], [1, 0])

        // Tracking a local branch isn't tracking origin.
        try await git(local, "branch", "--set-upstream-to=main")
        result = try await compare(local, FakeGitHub(remote: remote))
        XCTAssertEqual(result.base, "origin/main")

        try await git(local, "checkout", "-q", "--detach")
        result = try await compare(local, FakeGitHub(remote: remote))
        XCTAssertEqual(result.base, "origin/main")
    }

    func testThrowsWhenUpstreamWasDeletedOnGitHub() async throws {
        let (remote, local) = try await makeClone()
        try await git(remote, "branch", "gone")
        try await git(local, "fetch", "-q")
        try await git(local, "checkout", "-q", "gone")
        try await git(remote, "branch", "-D", "gone")
        await assertUnavailable("origin/gone no longer exists on GitHub.") {
            try await self.compare(local, FakeGitHub(remote: remote))
        }
    }

    func testThrowsForShallowCloneAndMissingTrackingRef() async throws {
        let (remote, local) = try await makeClone()
        try await commit(remote, "second")
        let shallow = temporaryFolder()
        try await git(remote, "clone", "-q", "--depth", "1", "file://\(remote.path)", shallow.path)
        try await commit(shallow, "mine")
        await assertUnavailable("Can't count commits in a shallow clone.") {
            try await self.compare(shallow, FakeGitHub(remote: remote))
        }

        try await git(local, "update-ref", "-d", "refs/remotes/origin/main")
        try await git(local, "symbolic-ref", "-d", "refs/remotes/origin/HEAD")
        await assertUnavailable("origin/main has never been fetched. Run git fetch to compare.") {
            try await self.compare(local, FakeGitHub(remote: remote))
        }
    }

    func testThrowsWithoutRunningAnythingForUnusableRows() async throws {
        let gh = FakeGitHub(remote: temporaryFolder())
        func row(_ status: WorkspaceStatus?, repository: String? = "o/r", error: String? = nil) -> WorkspaceRow {
            WorkspaceRow(
                id: URL(fileURLWithPath: "/nowhere"),
                checkout: WorkspaceCheckout(folder: "x", repository: repository, branch: "main", isLinked: false),
                status: status, error: error
            )
        }
        func status(_ head: String?) -> WorkspaceStatus {
            WorkspaceStatus(changedFiles: 0, ahead: nil, behind: nil, upstream: nil, lastCommit: nil, headOID: head)
        }
        let client = try makeClient(gh)
        await assertUnavailable("broken") { try await client.liveComparison(for: row(nil, error: "broken")) }
        await assertUnavailable("This checkout has no commits yet.") {
            try await client.liveComparison(for: row(status(nil)))
        }
        await assertUnavailable("origin is not a GitHub repository.") {
            try await client.liveComparison(for: row(status("abc"), repository: nil))
        }
        let calls = await gh.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testPropagatesGitHubFailure() async throws {
        let (_, local) = try await makeClone()
        do {
            _ = try await compare(local, FakeGitHub(remote: local, fails: true))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? GitHubError, .commandFailed(exitCode: 1, stderr: "offline"))
        }
    }

    // MARK: - Helpers

    private func assertUnavailable(
        _ message: String, line: UInt = #line, _ work: () async throws -> LiveComparison
    ) async {
        do {
            let result = try await work()
            XCTFail("Expected an error, got \(result)", line: line)
        } catch {
            XCTAssertEqual(error as? PRBarConfigError, .unreadable(message), line: line)
        }
    }

    private func makeClient(_ runner: FakeGitHub) throws -> GitHubClient {
        try GitHubClient(runner: runner, ghURL: URL(fileURLWithPath: "/fake/gh"), environment: [:])
    }

    private func compare(_ local: URL, _ gh: FakeGitHub) async throws -> LiveComparison {
        let counter = WorktreeCounter()
        let info = try await counter.checkout(at: local)
        let row = WorkspaceRow(
            id: local,
            checkout: WorkspaceCheckout(folder: "local", repository: "o/r", branch: info.branch, isLinked: false),
            status: try await counter.status(at: local), error: nil
        )
        return try await makeClient(gh).liveComparison(for: row)
    }

    private func temporaryFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeClone() async throws -> (remote: URL, local: URL) {
        let remote = temporaryFolder(), local = temporaryFolder()
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try await git(remote, "init", "-q", "-b", "main")
        try await commit(remote, "initial")
        try await git(remote, "clone", "-q", remote.path, local.path)
        return (remote, local)
    }

    private func commit(_ repo: URL, _ message: String) async throws {
        try await git(repo, "commit", "-q", "--allow-empty", "-m", message)
    }

    @discardableResult
    private func git(_ repo: URL, _ arguments: String...) async throws -> String {
        try await throwawayGit(repo, arguments)
    }
}

private func throwawayGit(_ repo: URL, _ arguments: [String]) async throws -> String {
    let result = try await FoundationProcessRunner().run(
        executable: URL(fileURLWithPath: "/usr/bin/git"),
        arguments: ["-C", repo.path] + arguments,
        environment: [
            "PATH": "/usr/bin:/bin", "HOME": repo.path,
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
        ]
    )
    guard result.exitCode == 0 else {
        throw PRBarConfigError.unreadable("git \(arguments) failed: \(result.stderrString)")
    }
    return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Runs Git for real and answers `gh api` from a local repository.
private actor FakeGitHub: ProcessRunning {
    let remote: URL
    let pageSize: Int
    let fails: Bool
    var calls: [[String]] = []

    init(remote: URL, pageSize: Int = 100, fails: Bool = false) {
        self.remote = remote
        self.pageSize = pageSize
        self.fails = fails
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        guard executable.path == "/fake/gh" else {
            XCTAssertEqual(environment["GIT_NO_LAZY_FETCH"], "1")
            XCTAssertFalse(arguments.contains("fetch"))
            return try await FoundationProcessRunner().run(
                executable: executable, arguments: arguments, environment: environment
            )
        }
        calls.append(arguments)
        if fails { return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("offline".utf8)) }
        let json: Any
        if arguments[1] == "graphql" {
            let ref = arguments.first { $0.hasPrefix("ref=") }.map { String($0.dropFirst(4)) } ?? "refs/heads/main"
            let oid = try? await throwawayGit(remote, ["rev-parse", "--verify", ref])
            let branch: Any = oid.map { ["name": "main", "target": ["oid": $0]] as [String: Any] } ?? NSNull()
            json = ["data": ["repository": ["branch": branch]]]
        } else {
            let url = URLComponents(string: arguments[1])!
            let range = url.path.components(separatedBy: "/compare/")[1].components(separatedBy: "...")
            let page = Int(url.queryItems!.first { $0.name == "page" }!.value!)!
            let commits = try await throwawayGit(remote, ["rev-list", "--reverse", "\(range[0])..\(range[1])"])
                .split(separator: "\n").map(String.init)
            let behind = try await throwawayGit(remote, ["rev-list", "--count", "\(range[1])..\(range[0])"])
            json = [
                "ahead": commits.count, "behind": Int(behind)!,
                "mergeBase": try await throwawayGit(remote, ["merge-base", range[0], range[1]]),
                "commits": Array(commits.dropFirst((page - 1) * pageSize).prefix(pageSize)),
            ] as [String: Any]
        }
        return ProcessResult(exitCode: 0, stdout: try JSONSerialization.data(withJSONObject: json), stderr: Data())
    }
}
