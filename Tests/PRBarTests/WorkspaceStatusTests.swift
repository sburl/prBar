import XCTest
@testable import PRBarCore

/// Runs real Git, but only in throwaway repositories under the temporary directory.
final class WorkspaceStatusTests: XCTestCase {
    private let commitDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testUnbornBranchCountsUntrackedFiles() async throws {
        let repo = try await makeRepo(commit: false)
        try write("a", to: "nested/one.txt", in: repo)
        try write("b", to: "nested/two.txt", in: repo)
        let status = try await WorktreeCounter().status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 2, ahead: nil, behind: nil, upstream: nil, lastCommit: nil
        ))
    }

    func testCountsEachChangedFileOnce() async throws {
        let repo = try await makeRepo()
        // The original path looks like an untracked record, so it must be skipped.
        try await git(repo, "mv", "? old.txt", "new name.txt")
        try write("staged", to: "base.txt", in: repo)
        try await git(repo, "add", "base.txt")
        try write("staged, then edited", to: "base.txt", in: repo)
        try write("x", to: "line\nbreak.txt", in: repo)
        try write("ignored.txt", to: ".git/info/exclude", in: repo)
        try write("x", to: "ignored.txt", in: repo)
        let status = try await WorktreeCounter().status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 3, ahead: nil, behind: nil, upstream: nil, lastCommit: commitDate,
            headOID: status.headOID
        ))
    }

    func testComparesUpstreamAndDistinguishesGoneAndDetachedFromZero() async throws {
        let repo = try await makeRepo()
        try await git(repo, "branch", "base")
        try await git(repo, "branch", "--set-upstream-to=base")
        // User config must not suppress the comparison or hide untracked files.
        try await git(repo, "config", "status.aheadBehind", "false")
        try await git(repo, "config", "status.showUntrackedFiles", "no")
        let counter = WorktreeCounter()

        var status = try await counter.status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 0, ahead: 0, behind: 0, upstream: "base", lastCommit: commitDate,
            headOID: status.headOID
        ))

        try await git(repo, "checkout", "-q", "base")
        try await git(repo, "commit", "-q", "--allow-empty", "-m", "upstream")
        try await git(repo, "checkout", "-q", "main")
        try await git(repo, "commit", "-q", "--allow-empty", "-m", "local 1")
        try await git(repo, "commit", "-q", "--allow-empty", "-m", "local 2")
        try write("x", to: "untracked.txt", in: repo)
        status = try await counter.status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 1, ahead: 2, behind: 1, upstream: "base", lastCommit: commitDate,
            headOID: status.headOID
        ))

        try await git(repo, "update-ref", "-d", "refs/heads/base")
        status = try await counter.status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 1, ahead: nil, behind: nil, upstream: "base", lastCommit: commitDate,
            headOID: status.headOID
        ))

        try await git(repo, "checkout", "-q", "--detach")
        status = try await counter.status(at: repo)
        XCTAssertEqual(status, WorkspaceStatus(
            changedFiles: 1, ahead: nil, behind: nil, upstream: nil, lastCommit: commitDate,
            headOID: status.headOID
        ))
    }

    func testUsesInjectedRunnerWithoutOptionalLocks() async throws {
        let runner = StubRunner([
            ProcessResult(exitCode: 0, stdout: Data("# branch.oid abc123\0u UU conflict\0".utf8), stderr: Data()),
            ProcessResult(exitCode: 0, stdout: Data("1700000000\n".utf8), stderr: Data()),
        ])
        let gitURL = URL(fileURLWithPath: "/custom/git")
        let status = try await WorktreeCounter(runner: runner, gitURL: gitURL)
            .status(at: URL(fileURLWithPath: "/work/repo"))
        XCTAssertEqual(status.changedFiles, 1)
        XCTAssertEqual(status.lastCommit, commitDate)
        XCTAssertEqual(status.headOID, "abc123")
        let calls = await runner.calls
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            XCTAssertEqual(call.executable, gitURL)
            XCTAssertEqual(Array(call.arguments.prefix(3)), ["-C", "/work/repo", "--no-optional-locks"])
        }
        XCTAssertTrue(calls[1].arguments.contains("abc123"))
    }

    func testThrowsInsteadOfReportingCleanOnFailureOrMalformedOutput() async {
        for result in [
            ProcessResult(exitCode: 128, stdout: Data(), stderr: Data("fatal".utf8)),
            ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()),
            ProcessResult(exitCode: 0, stdout: Data("# branch.oid abc\0# branch.ab +? -?\0".utf8), stderr: Data()),
        ] {
            do {
                _ = try await WorktreeCounter(runner: StubRunner([result]))
                    .status(at: URL(fileURLWithPath: "/work/repo"))
                XCTFail("Expected an error")
            } catch {
                XCTAssertEqual(
                    error as? PRBarConfigError, .unreadable(result.exitCode == 128 ? "fatal" : "Could not read Git status for /work/repo.")
                )
            }
        }
    }

    private func makeRepo(commit: Bool = true) async throws -> URL {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: repo) }
        try await git(repo, "init", "-q", "-b", "main")
        if commit {
            try write("base", to: "base.txt", in: repo)
            try write("a file that will be renamed", to: "? old.txt", in: repo)
            try await git(repo, "add", ".")
            try await git(repo, "commit", "-q", "-m", "initial")
        }
        return repo
    }

    private func write(_ text: String, to path: String, in repo: URL) throws {
        let file = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }

    private func git(_ repo: URL, _ arguments: String...) async throws {
        let date = "\(Int(commitDate.timeIntervalSince1970)) +0000"
        let result = try await FoundationProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repo.path] + arguments,
            environment: [
                "PATH": "/usr/bin:/bin", "HOME": repo.path,
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date,
            ]
        )
        guard result.exitCode == 0 else {
            throw PRBarConfigError.unreadable("git \(arguments) failed: \(result.stderrString)")
        }
    }
}

private actor StubRunner: ProcessRunning {
    var results: [ProcessResult]
    var calls: [(executable: URL, arguments: [String])] = []

    init(_ results: [ProcessResult]) {
        self.results = results
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        calls.append((executable, arguments))
        return results.removeFirst()
    }
}
