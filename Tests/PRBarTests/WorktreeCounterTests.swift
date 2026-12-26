import XCTest
@testable import PRBarCore

final class CloneDiscoveryTests: XCTestCase {
    func testGitHubOrigins() {
        for url in [
            "https://github.com/Org/Project.git\n",
            "git@GitHub.com:Org/Project.git",
            "ssh://git@github.com:22/Org/Project",
            "https://github.com/Org/Project/",
        ] {
            XCTAssertEqual(WorktreeCounter.githubRepo(fromOrigin: url)?.id, "org/project", url)
        }
        for url in [
            "https://github.com.example.org/Org/Project",
            "git@gitlab.com:Org/Project.git",
            "https://github.com/Org/Project/issues",
            "/local/Org/Project",
            "Org/Project",
        ] {
            XCTAssertNil(WorktreeCounter.githubRepo(fromOrigin: url), url)
        }
    }

    func testFindsRenamedCloneAndRejectsNamesakeWithDifferentOwner() async throws {
        let root = try workspace(primary: ["Project", "local"])
        let runner = OriginRunner([
            "Project": "https://github.com/other/Project.git",
            "local": "git@github.com:Org/PROJECT.git",
        ])
        let counter = WorktreeCounter(runner: runner, searchRoots: [root, root])
        let repos = [
            TrackedRepo(owner: "org", name: "Project"),
            TrackedRepo(owner: "missing", name: "Project"),
        ]
        let matches = await counter.localCloneURLs(for: repos)
        XCTAssertEqual(matches.mapValues(\.lastPathComponent), ["org/project": "local"])
        let queries = await runner.queries
        XCTAssertEqual(queries.sorted(), ["Project", "local"])
    }

    func testPrefersPrimaryThenCanonicalNameAndFallsBackToLinkedCheckout() async throws {
        let root = try workspace(primary: ["alias", "Project"], linked: ["feature"])
        let runner = OriginRunner([
            "alias": "https://github.com/Org/Project",
            "Project": "https://github.com/Org/Project",
            "feature": "https://github.com/Org/Project",
        ])
        let counter = WorktreeCounter(runner: runner, searchRoots: [root])
        let repo = TrackedRepo(owner: "Org", name: "Project")
        for expected in ["Project", "alias", "feature"] {
            let clone = await counter.localCloneURL(for: repo)
            XCTAssertEqual(clone?.lastPathComponent, expected)
            try FileManager.default.removeItem(at: root.appendingPathComponent(expected))
        }
    }

    func testExplicitPathIsAuthoritativeEvenWhenMissing() async throws {
        let root = try workspace(primary: ["Project", "override"])
        let runner = OriginRunner(["Project": "https://github.com/Org/Project.git"])
        let counter = WorktreeCounter(runner: runner, searchRoots: [root])
        var repo = TrackedRepo(owner: "Org", name: "Project", localPath: root.appendingPathComponent("override").path)
        let explicit = await counter.localCloneURL(for: repo)
        XCTAssertEqual(explicit?.lastPathComponent, "override")
        repo.localPath = root.appendingPathComponent("missing").path
        let missing = await counter.localCloneURL(for: repo)
        XCTAssertNil(missing)
        let queries = await runner.queries
        XCTAssertTrue(queries.isEmpty)
    }

    private func workspace(primary: [String], linked: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for name in primary {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("\(name)/.git"), withIntermediateDirectories: true
            )
        }
        for name in linked {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent(".git"))
        }
        return root
    }
}

private actor OriginRunner: ProcessRunning {
    let origins: [String: String]
    var queries: [String] = []

    init(_ origins: [String: String]) {
        self.origins = origins
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        XCTAssertEqual(arguments.first, "-C")
        XCTAssertEqual(Array(arguments.dropFirst(2)), ["remote", "get-url", "origin"])
        let folder = URL(fileURLWithPath: arguments[1]).lastPathComponent
        queries.append(folder)
        guard let origin = origins[folder] else {
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }
        return ProcessResult(exitCode: 0, stdout: Data(origin.utf8), stderr: Data())
    }
}
