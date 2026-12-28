import XCTest
@testable import PRBarCore

final class WorkspaceTests: XCTestCase {
    func testSeparateGitDirectoryAndBrokenSibling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bad"), withIntermediateDirectories: true)
        try Data("gitdir: ../missing\n".utf8).write(to: root.appendingPathComponent("bad/.git"))
        let result = try await FoundationProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["init", "-b", "topic", "--separate-git-dir", root.appendingPathComponent("metadata").path,
                        root.appendingPathComponent("good").path],
            environment: ["PATH": "/usr/bin:/bin", "HOME": root.path]
        )
        XCTAssertEqual(result.exitCode, 0)
        let rows = try await WorktreeCounter().workspace(at: root)
        XCTAssertEqual(rows.map(\.folder), ["bad", "good"])
        XCTAssertNotNil(rows.first?.error)
        XCTAssertEqual(rows.last?.branch, "topic")
        XCTAssertEqual(rows.last?.isLinked, false)
    }

    func testWorktreeWithSpacesAndDetachedHEAD() throws {
        let data = Data("worktree /tmp/main clone\0HEAD abc\0branch refs/heads/fix/one\0\0worktree /tmp/second\0HEAD abc\0detached\0\0".utf8)
        let first = try XCTUnwrap(WorktreeCounter.checkoutInfo(in: data, for: URL(fileURLWithPath: "/tmp/main clone")))
        XCTAssertEqual(first.branch, "fix/one")
        XCTAssertFalse(first.isLinked)
        let other = try XCTUnwrap(WorktreeCounter.checkoutInfo(in: data, for: URL(fileURLWithPath: "/tmp/second")))
        XCTAssertNil(other.branch)
        XCTAssertTrue(other.isLinked)
        XCTAssertNil(WorktreeCounter.checkoutInfo(in: data, for: URL(fileURLWithPath: "/tmp/unrelated")))
    }

    func testWorkspaceShowsGitHubAndLocalClonesWithoutRecursingOrPrintingRemoteURLs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["short", "local", "other/nested"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("\(path)/.git"), withIntermediateDirectories: true
            )
        }
        let rows = try await WorktreeCounter(runner: WorkspaceRunner()).workspace(at: root)
        XCTAssertEqual(rows.map(\.folder), ["local", "short"])
        XCTAssertEqual(rows.map(\.repository), [nil, "example/renamed"])
        XCTAssertEqual(rows.map(\.branch), ["main", "main"])
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        XCTAssertFalse(json.contains("github.com"))
        XCTAssertFalse(json.contains("/private"))
    }
}

private struct WorkspaceRunner: ProcessRunning {
    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        let path = arguments[1]
        let output: String
        if arguments.contains("worktree") {
            output = "worktree \(path)\0HEAD abc\0branch refs/heads/main\0\0"
        } else {
            XCTAssertEqual(Array(arguments.dropFirst(2)), ["remote", "get-url", "origin"])
            output = path.hasSuffix("/short") ? "https://github.com/example/renamed.git" : "/private/local"
        }
        return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
    }
}
