import XCTest
@testable import PRBarCore

final class MenuBarTitleTests: XCTestCase {
    func testLargeWorkspaceShowsLabeledTotalAndFlagsFailures() {
        let repos = (1...14).map { RepoSnapshot(repo: TrackedRepo(owner: "org", name: String($0))) }
        var snapshot = DashboardSnapshot(repos: repos, fetchedAt: Date())
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: false), "prBar 0")
        snapshot.repos[0].pullRequests = [.fixture(repoID: "org/1", number: 1, author: "app/dependabot")]
        snapshot.repos[1].error = "offline"
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: false), "prBar 0 !")
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: true), "prBar 1 !")
    }

    func testCompactPerRepoCounts() {
        let one = TrackedRepo(owner: "octocat", name: "one", shortLabel: "O1")
        let two = TrackedRepo(owner: "octocat", name: "two", shortLabel: "O2")
        let three = TrackedRepo(owner: "octocat", name: "three", shortLabel: "O3")
        let four = TrackedRepo(owner: "octocat", name: "four", shortLabel: "O4")
        let snapshot = DashboardSnapshot(repos: [
            RepoSnapshot(
                repo: one,
                pullRequests: [
                    .fixture(repoID: one.id, number: 1, author: "octocat"),
                    .fixture(repoID: one.id, number: 2, author: "app/dependabot"),
                ]
            ),
            RepoSnapshot(
                repo: two,
                pullRequests: [.fixture(repoID: two.id, number: 3)]
            ),
            RepoSnapshot(repo: three, pullRequests: []),
            RepoSnapshot(repo: four, error: "gh failed"),
        ])

        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: false), "1·1·—")
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: true), "2·1·—")
        XCTAssertEqual(snapshot.totalVisible(includeDependabot: false), 2)
        XCTAssertEqual(snapshot.hiddenDependabotCount, 1)
        XCTAssertTrue(snapshot.tooltip(includeDependabot: false).contains("Dependabot not counted: 1"))
        XCTAssertEqual(
            snapshot.reposOrderedForMenu(includeDependabot: false).map(\.repo.shortLabel),
            ["O1", "O2", "O4", "O3"]
        )
    }

    func testAllZeroTitle() {
        let one = TrackedRepo(owner: "octocat", name: "one", shortLabel: "O1")
        let snapshot = DashboardSnapshot(repos: [RepoSnapshot(repo: one, pullRequests: [])])
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: false), "✓")
    }

    func testDependabotOnlyRepoHiddenWhenNotCounted() {
        let one = TrackedRepo(owner: "octocat", name: "one", shortLabel: "O1")
        let two = TrackedRepo(owner: "octocat", name: "two", shortLabel: "O2")
        let snapshot = DashboardSnapshot(repos: [
            RepoSnapshot(
                repo: one,
                pullRequests: [.fixture(repoID: one.id, number: 1, author: "app/dependabot")]
            ),
            RepoSnapshot(repo: two, pullRequests: [.fixture(repoID: two.id, number: 2)]),
        ])
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: false), "1")
        XCTAssertEqual(snapshot.menuBarTitle(includeDependabot: true), "1·1")
        XCTAssertEqual(
            snapshot.reposOrderedForMenu(includeDependabot: false).map(\.repo.shortLabel),
            ["O2", "O1"]
        )
    }

    func testMenuRowTitleSegments() {
        let repo = TrackedRepo(owner: "octocat", name: "acorn", displayName: "Acorn-Compute")
        var snapshot = RepoSnapshot(
            repo: repo,
            pullRequests: (1...3).map { .fixture(repoID: repo.id, number: $0) },
            branchCount: 32,
            worktreeCount: 1
        )
        XCTAssertEqual(
            snapshot.menuRowTitle(includeDependabot: false),
            "Acorn-Compute  3 PRs | 32 branches | 1 worktree"
        )

        snapshot.branchCount = nil
        snapshot.worktreeCount = nil
        XCTAssertEqual(snapshot.menuRowTitle(includeDependabot: false), "Acorn-Compute  3 PRs")

        let errored = RepoSnapshot(repo: repo, error: "gh failed", branchCount: 5)
        XCTAssertEqual(errored.menuRowTitle(includeDependabot: false), "Acorn-Compute  — | 5 branches")
    }

    func testStatusGlyphsAndMenuTitle() {
        let changesRequested = PullRequest(
            repoID: "octocat/one",
            number: 7,
            title: "fix things",
            url: URL(string: "https://github.com/octocat/one/pull/7")!,
            isDraft: false,
            authorLogin: "octocat",
            reviewDecision: .changesRequested
        )
        XCTAssertEqual(changesRequested.statusGlyphs, "±")
        XCTAssertEqual(changesRequested.statusSummary, "Changes requested")
        XCTAssertEqual(changesRequested.menuTitle(markDependabot: true), "       ·  #7 ±  fix things")

        let clean = PullRequest.fixture(number: 8)
        XCTAssertEqual(clean.statusGlyphs, "")
        XCTAssertNil(clean.statusSummary)
        XCTAssertEqual(clean.menuTitle(markDependabot: true), "       ·  #8  example")

        let approved = PullRequest(
            repoID: "octocat/one",
            number: 9,
            title: "ship it",
            url: URL(string: "https://github.com/octocat/one/pull/9")!,
            isDraft: false,
            authorLogin: "octocat",
            reviewDecision: .approved
        )
        XCTAssertEqual(approved.statusGlyphs, "✓")
    }

    func testOpenedDateUsesGivenTimeZone() throws {
        // 2026-08-13T02:30Z is still the evening of 08-12 in Los Angeles.
        let pr = PullRequest(
            repoID: "octocat/one",
            number: 7,
            title: "late night",
            url: URL(string: "https://github.com/octocat/one/pull/7")!,
            isDraft: false,
            authorLogin: "octocat",
            createdAt: Date(timeIntervalSince1970: 1_786_588_200)
        )
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(pr.openedDateLabel(in: utc), "08-13")
        XCTAssertEqual(pr.openedDateLabel(in: losAngeles), "08-12")
        XCTAssertEqual(
            pr.menuTitle(markDependabot: true, timeZone: losAngeles),
            "08-12  ·  #7  late night"
        )
    }

    func testCheckGlyphsSitBetweenDateAndNumber() {
        func pr(_ status: CheckStatus?, queued: Bool = false) -> PullRequest {
            PullRequest(
                repoID: "octocat/one",
                number: 7,
                title: "fix things",
                url: URL(string: "https://github.com/octocat/one/pull/7")!,
                isDraft: false,
                authorLogin: "octocat",
                checkStatus: status,
                isInMergeQueue: queued
            )
        }
        XCTAssertEqual(pr(.passing).menuTitle(markDependabot: true), "       ✓  #7  fix things")
        XCTAssertEqual(pr(.failing).menuTitle(markDependabot: true), "       ✗  #7  fix things")
        XCTAssertEqual(pr(.pending).menuTitle(markDependabot: true), "       ⧖  #7  fix things")
        XCTAssertEqual(pr(.passing, queued: true).menuTitle(markDependabot: true), "       ✓ ⇢  #7  fix things")

        XCTAssertEqual(pr(.failing).checkSummary, "CI failing")
        XCTAssertEqual(pr(.pending, queued: true).checkSummary, "CI pending, in merge queue")
        XCTAssertEqual(pr(nil, queued: true).checkSummary, "In merge queue")
        XCTAssertNil(pr(nil).checkSummary)
    }

    func testCheckStatusFromRollupState() {
        XCTAssertEqual(CheckStatus(rollupState: "SUCCESS"), .passing)
        XCTAssertEqual(CheckStatus(rollupState: "FAILURE"), .failing)
        XCTAssertEqual(CheckStatus(rollupState: "ERROR"), .failing)
        XCTAssertEqual(CheckStatus(rollupState: "PENDING"), .pending)
        XCTAssertEqual(CheckStatus(rollupState: "EXPECTED"), .pending)
        XCTAssertNil(CheckStatus(rollupState: "SOMETHING_NEW"))
    }

    func testHeaderSummaryTotals() {
        let one = TrackedRepo(owner: "octocat", name: "one")
        let two = TrackedRepo(owner: "octocat", name: "two")
        let snapshot = DashboardSnapshot(repos: [
            RepoSnapshot(
                repo: one,
                pullRequests: [.fixture(repoID: one.id, number: 1)],
                branchCount: 30,
                worktreeCount: 4
            ),
            RepoSnapshot(
                repo: two,
                pullRequests: [.fixture(repoID: two.id, number: 2)],
                branchCount: 12
            ),
        ])
        XCTAssertEqual(
            snapshot.headerSummary(includeDependabot: false),
            "2 open PRs | 42 branches | 4 worktrees"
        )

        let bare = DashboardSnapshot(repos: [RepoSnapshot(repo: one)])
        XCTAssertEqual(bare.headerSummary(includeDependabot: false), "No open PRs")
    }

    func testEmptyTitle() {
        XCTAssertEqual(DashboardSnapshot.empty.menuBarTitle(includeDependabot: false), "prBar")
    }
}
