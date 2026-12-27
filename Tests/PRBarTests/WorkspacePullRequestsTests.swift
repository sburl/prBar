import XCTest
@testable import PRBarCore

private struct MockRunner: ProcessRunning {
    var handler: @Sendable ([String]) -> ProcessResult

    func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws -> ProcessResult {
        XCTAssertEqual(executable.path, "/usr/bin/gh")
        XCTAssertEqual(environment, ["TOKEN": "x"])
        return handler(arguments)
    }
}

final class WorkspacePullRequestsTests: XCTestCase {
    private func client(_ handler: @escaping @Sendable ([String]) -> ProcessResult) throws -> GitHubClient {
        try GitHubClient(
            runner: MockRunner(handler: handler),
            ghURL: URL(fileURLWithPath: "/usr/bin/gh"),
            environment: ["TOKEN": "x"]
        )
    }

    private static func result(_ json: String, exitCode: Int32 = 0) -> ProcessResult {
        ProcessResult(exitCode: exitCode, stdout: Data(json.utf8), stderr: Data("boom".utf8))
    }

    private static func pulls(_ nodes: String = "", more: Bool = false) -> String {
        #"{"pageInfo":{"hasNextPage":\#(more)},"nodes":[\#(nodes)]}"#
    }

    private static func node(_ number: Int, head: String?, ref: String, draft: Bool = false) -> String {
        let repo = head.map { #"{"nameWithOwner":"\#($0)"}"# } ?? "null"
        return #"{"number":\#(number),"title":"PR","url":"https://github.com/o/r/pull/\#(number)","isDraft":\#(draft),"headRefName":"\#(ref)","headRepository":\#(repo)}"#
    }

    func testBranchEquality() {
        let branch = WorkspaceBranch(repository: "Octo/One", branch: "Fix")
        XCTAssertEqual(Set([branch, .init(repository: "octo/one", branch: "Fix")]).count, 1)
        XCTAssertNotEqual(branch, .init(repository: "Octo/One", branch: "fix"))
    }

    func testBatchesReposAndPassesNamesAsVariables() async throws {
        let odd = #"a"b$c"#
        let one = WorkspaceBranch(repository: "Octo/One", branch: "fix")
        let quoted = WorkspaceBranch(repository: "octo/one", branch: odd)
        let two = WorkspaceBranch(repository: "octo/two", branch: "main")
        let client = try client { arguments in
            XCTAssertEqual(Array(arguments.prefix(3)), ["api", "graphql", "-f"])
            let query = arguments[3]
            XCTAssertEqual(query.components(separatedBy: "repository(owner:").count - 1, 2)
            XCTAssertEqual(query.components(separatedBy: "headRefName: $").count - 1, 3)
            XCTAssertFalse(query.contains(odd))
            for value in ["o0=octo", "n0=one", "b0=\(odd)", "b1=fix", "n1=two", "b2=main"] {
                XCTAssertTrue(arguments.contains(value), value)
            }
            return Self.result("""
            {"data":{"r0":{"nameWithOwner":"Octo/One","b0":\(Self.pulls()),\
            "b1":\(Self.pulls(Self.node(7, head: "octo/one", ref: "fix", draft: true)))},\
            "r1":{"nameWithOwner":"octo/two","b2":\(Self.pulls())}}}
            """)
        }

        let found = try await client.workspacePullRequests(for: [one, quoted, two, one])
        XCTAssertEqual(found, [
            one: [WorkspacePR(number: 7, title: "PR", url: URL(string: "https://github.com/o/r/pull/7")!, isDraft: true)],
            quoted: [],
            two: [],
        ])
    }

    func testExcludesForksDeletedHeadsAndCaseMismatches() async throws {
        let branch = WorkspaceBranch(repository: "old/name", branch: "main")
        let client = try client { _ in
            let nodes = [
                Self.node(1, head: "fork/name", ref: "main"),
                Self.node(2, head: nil, ref: "main"),
                Self.node(3, head: "new/name", ref: "Main"),
                Self.node(4, head: "New/Name", ref: "main"),
            ].joined(separator: ",")
            return Self.result(#"{"data":{"r0":{"nameWithOwner":"new/name","b0":\#(Self.pulls(nodes))}}}"#)
        }
        let found = try await client.workspacePullRequests(for: [branch])
        XCTAssertEqual(found[branch]?.map(\.number), [4])
    }

    func testPartialDataLeavesUnavailableKeysMissing() async throws {
        let branches = ["a", "b", "c"].map { WorkspaceBranch(repository: "o/one", branch: $0) }
        let gone = WorkspaceBranch(repository: "o/two", branch: "main")
        let invalid = WorkspaceBranch(repository: "nope", branch: "main")
        let client = try client { _ in
            Self.result("""
            {"data":{"r0":{"nameWithOwner":"o/one","b0":\(Self.pulls()),"b1":null,\
            "b2":\(Self.pulls(more: true))},"r1":null},"errors":[{"message":"x"}]}
            """, exitCode: 1)
        }
        let found = try await client.workspacePullRequests(for: branches + [gone, invalid])
        XCTAssertEqual(found, [branches[0]: []])
    }

    func testFailedBatchKeepsOtherBatches() async throws {
        let branches = (100..<160).map { WorkspaceBranch(repository: "o/r", branch: "b\($0)") }
        let client = try client { arguments in
            guard arguments.contains("b0=b100") else { return Self.result("", exitCode: 1) }
            let fields = (0..<50).map { "\"b\($0)\":\(Self.pulls())" }.joined(separator: ",")
            return Self.result(#"{"data":{"r0":{"nameWithOwner":"o/r",\#(fields)}}}"#)
        }
        let found = try await client.workspacePullRequests(for: branches)
        XCTAssertEqual(Set(found.keys), Set(branches.prefix(50)))
    }

    func testTotalFailureThrowsAndEmptyInputSkipsGh() async throws {
        let failing = try client { _ in Self.result(#"{"data":null}"#, exitCode: 1) }
        do {
            _ = try await failing.workspacePullRequests(for: [.init(repository: "o/r", branch: "b")])
            XCTFail("expected commandFailed")
        } catch let error as GitHubError {
            XCTAssertEqual(error, .commandFailed(exitCode: 1, stderr: "boom"))
        }

        let unused = try client { _ in
            XCTFail("gh should not run")
            return Self.result("")
        }
        let found = try await unused.workspacePullRequests(for: [])
        XCTAssertTrue(found.isEmpty)
    }
}
