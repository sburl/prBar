import XCTest
@testable import PRBarCore

final class WorkspaceDashboardTests: XCTestCase {
    func testLookupKeySearchAndQuietThreshold() {
        let now = Date()
        let month: TimeInterval = 30 * 86400
        func makeRow(linked: Bool, branch: String?, age: TimeInterval) -> WorkspaceRow {
            WorkspaceRow(
                id: URL(fileURLWithPath: "/tmp/alias"),
                checkout: WorkspaceCheckout(folder: "alias", repository: "owner/project", branch: branch, isLinked: linked),
                status: WorkspaceStatus(changedFiles: 1, ahead: nil, behind: nil, upstream: nil,
                                        lastCommit: now.addingTimeInterval(-age)),
                error: nil
            )
        }
        let row = makeRow(linked: true, branch: "Feature", age: month)
        XCTAssertEqual(row.key, WorkspaceBranch(repository: "Owner/project", branch: "Feature"))
        for query in ["", "Alias", " owner/PRO ", "feat"] { XCTAssertTrue(row.matches(query)) }
        XCTAssertFalse(row.matches("unrelated"))
        XCTAssertTrue(row.quietWorktree(at: now))
        XCTAssertFalse(makeRow(linked: true, branch: "main", age: month - 1).quietWorktree(at: now))
        XCTAssertFalse(makeRow(linked: false, branch: "main", age: month).quietWorktree(at: now))
        XCTAssertNil(makeRow(linked: true, branch: nil, age: month).key)
    }

    func testBrokenFolderDoesNotHideOtherCheckouts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["repo10", "repo2", "bad", "repo1", "repo3", "repo4"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("\(name)/.git"), withIntermediateDirectories: true
            )
        }
        let rows = try await WorktreeCounter(runner: DashboardRunner()).dashboardRows(at: root)
        XCTAssertEqual(rows.map(\.id.lastPathComponent), ["bad", "repo1", "repo2", "repo3", "repo4", "repo10"])
        XCTAssertNotNil(rows.first?.error)
        XCTAssertNil(rows.first?.status)
        XCTAssertEqual(rows.compactMap(\.status).count, 5)
        XCTAssertTrue(rows.dropFirst().allSatisfy { $0.checkout?.branch == "main" && $0.error == nil })
    }
}

private struct DashboardRunner: ProcessRunning {
    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        let path = arguments[1]
        if path.hasSuffix("/bad") { return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data()) }
        let output: String
        if arguments.contains("worktree") {
            output = "worktree \(path)\0HEAD abc\0branch refs/heads/main\0\0"
        } else if arguments.contains("status") {
            output = "# branch.oid (initial)\0# branch.head main\0"
        } else {
            output = "git@github.com:owner/repo.git"
        }
        return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
    }
}
