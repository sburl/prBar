import XCTest
@testable import PRBarCore

private struct InboxRunner: ProcessRunning {
    let handler: @Sendable ([String]) -> (Int32, String)

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> ProcessResult {
        let (code, json) = handler(arguments)
        return ProcessResult(exitCode: code, stdout: Data(json.utf8), stderr: Data("gh failed".utf8))
    }
}

final class InboxTests: XCTestCase {
    private let one = TrackedRepo(owner: "octo", name: "one")
    private let two = TrackedRepo(owner: "octo", name: "two")

    private func client(_ handler: @escaping @Sendable ([String]) -> (Int32, String)) throws -> GitHubClient {
        try GitHubClient(runner: InboxRunner(handler: handler), ghURL: URL(fileURLWithPath: "/gh"))
    }

    func testPaginatesAndMergesReposByLastUpdate() async throws {
        let client = try client { args in
            if args.contains("name=two") { return (0, page([pull(9, repo: "two", day: 2)])) }
            if args.contains("after=c1") { return (0, page([pull(1, day: 1, ci: "FAILURE")])) }
            return (0, page([pull(3, day: 3, ci: "SUCCESS")], next: "c1"))
        }
        let snapshot = await client.fetchInbox(repos: [one, two, one])
        XCTAssertEqual(snapshot.items.map(\.pullRequest.number), [3, 9, 1])
        XCTAssertEqual(snapshot.items.map(\.ci), [.passing, .none, .failing])
        XCTAssertEqual(snapshot.items.filter { $0.matches(.failingCI) }.map(\.pullRequest.number), [1])
        XCTAssertTrue(snapshot.problems.isEmpty)
    }

    func testReviewRequestsIncludeOnlyTheViewersTeams() async throws {
        let team = #"{"requestedReviewer":{"__typename":"Team"}}"#
        let client = try client { args in
            if args.contains(where: { $0.hasPrefix("search=") }) {
                XCTAssertTrue(args.contains("search=repo:octo/one is:pr is:open review-requested:@me"))
                // #4 is stale in the search index: nobody is requested any more.
                return (0, """
                {"data":{"search":{"pageInfo":{"hasNextPage":false,"endCursor":null},
                "nodes":[{"url":"https://github.com/octo/one/pull/2"},{"url":"https://github.com/octo/one/pull/4"}]}}}
                """)
            }
            return (0, page([
                pull(1, requests: #"{"requestedReviewer":{"__typename":"User","login":"Me"}}"#),
                pull(2, requests: team),
                pull(3, requests: team),
                pull(4),
                pull(5, requests: #"{"requestedReviewer":{"__typename":"User","login":"other"}}"#),
            ]))
        }
        let snapshot = await client.fetchInbox(repos: [one])
        let requested = snapshot.items.filter { $0.matches(.reviewRequested) }.map(\.pullRequest.number)
        XCTAssertEqual(Set(requested), [1, 2])
        XCTAssertTrue(snapshot.problems.isEmpty)
    }

    func testFailuresStayWithTheirRepository() async throws {
        let client = try client { args in
            if args.contains("name=two") {
                return (1, #"{"data":{"viewer":{"login":"me"},"repository":null},"errors":[{"message":"No such repo"}]}"#)
            }
            if args.contains("after=c1") { return (1, "") }
            return (0, page([pull(1)], next: "c1"))
        }
        let snapshot = await client.fetchInbox(repos: [one, two])
        XCTAssertEqual(snapshot.items.map(\.pullRequest.number), [1])
        XCTAssertEqual(snapshot.problems.map(\.problem), [
            "Some pull requests are missing. gh failed", "No such repo",
        ])
        XCTAssertEqual(snapshot.results.map(\.loaded), [true, false])
    }

    func testFailedRefreshKeepsEarlierItemsButEmptyRefreshClearsThem() async throws {
        let first = await (try client { _ in (0, page([pull(1)])) }).fetchInbox(repos: [one])
        let failed = await (try client { _ in (1, "") }).fetchInbox(repos: [one])
        let empty = await (try client { _ in (0, page([])) }).fetchInbox(repos: [one])

        let kept = failed.retainingItems(from: first)
        XCTAssertEqual(kept.items, first.items)
        XCTAssertEqual(kept.problems.first?.problem, "Showing earlier results. gh failed")
        XCTAssertTrue(empty.retainingItems(from: first).items.isEmpty)
    }

    func testSearchMatchesEveryWordAcrossFields() async throws {
        let snapshot = await (try client { _ in (0, page([pull(12)])) }).fetchInbox(repos: [one])
        let item = try XCTUnwrap(snapshot.items.first)
        XCTAssertTrue(item.matches(search: ""))
        XCTAssertTrue(item.matches(search: "octo/ONE alice #12 change"))
        XCTAssertFalse(item.matches(search: "alice missing"))
    }
}

private func pull(
    _ number: Int, repo: String = "one", day: Int = 1, ci: String? = nil, requests: String = ""
) -> String {
    let rollup = ci.map { #"{"state":"\#($0)"}"# } ?? "null"
    return """
    {"number":\(number),"title":"Change \(number)","url":"https://github.com/octo/\(repo)/pull/\(number)",
    "isDraft":false,"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-0\(day)T00:00:00Z",
    "author":{"login":"alice"},"reviewDecision":null,"statusCheckRollup":\(rollup),
    "reviewRequests":{"nodes":[\(requests)]}}
    """
}

private func page(_ pulls: [String], next: String? = nil) -> String {
    let cursor = next.map { "\"\($0)\"" } ?? "null"
    return """
    {"data":{"viewer":{"login":"me"},"repository":{"nameWithOwner":"octo/one","pullRequests":{
    "pageInfo":{"hasNextPage":\(next != nil),"endCursor":\(cursor)},"nodes":[\(pulls.joined(separator: ","))]}}}}
    """
}
