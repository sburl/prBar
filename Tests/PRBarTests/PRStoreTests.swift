import Observation
import XCTest
import PRBarCore
@testable import PRBar

@MainActor
final class PRStoreTests: XCTestCase {
    private let one = TrackedRepo(owner: "octocat", name: "one")
    private let two = TrackedRepo(owner: "octocat", name: "two")

    private func makeSettings() -> SettingsStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let settings = SettingsStore(fileURL: url)
        settings.refreshInterval = 0
        settings.repos = [one]
        return settings
    }

    func testEditsDuringFetchCoalesceIntoOneRequestForCurrentRepos() async {
        let settings = makeSettings()
        var requests: [[TrackedRepo]] = []
        let store = PRStore(settings: settings) { repos in
            requests.append(repos)
            if requests.count == 1 {
                settings.repos = [self.one, self.two]
                settings.repos = [self.two]
                return DashboardSnapshot(repos: [RepoSnapshot(repo: self.one, error: "stale")])
            }
            return DashboardSnapshot(repos: repos.map { RepoSnapshot(repo: $0, branchCount: 7) })
        }

        await store.refresh()

        XCTAssertEqual(requests, [[one], [two]])
        XCTAssertEqual(store.snapshot.repos, [RepoSnapshot(repo: two, branchCount: 7)])
        XCTAssertNil(store.lastError)
        XCTAssertFalse(store.isRefreshing)
    }

    func testRenameAndReorderDuringFetchKeepCountsWithoutAnotherRequest() async {
        let settings = makeSettings()
        settings.repos = [one, two]
        var requests = 0
        let store = PRStore(settings: settings) { repos in
            requests += 1
            settings.repos = [self.two, self.one]
            settings.updateRepo(id: self.one.id, shortLabel: "AA", displayName: "Renamed")
            return DashboardSnapshot(repos: repos.enumerated().map { index, repo in
                RepoSnapshot(repo: repo, branchCount: index + 1)
            })
        }

        await store.refresh()

        XCTAssertEqual(requests, 1)
        XCTAssertEqual(store.snapshot.repos.map(\.repo.displayName), ["two", "Renamed"])
        XCTAssertEqual(store.snapshot.repos.last?.repo.shortLabel, "AA")
        XCTAssertEqual(store.snapshot.repos.map(\.branchCount), [2, 1])
    }

    func testChangingLocalCloneDuringFetchReplacesOldWorktreeCount() async {
        let settings = makeSettings()
        let store = PRStore(settings: settings) { repos in
            let repo = repos[0]
            if repo.localPath == nil {
                settings.repos[0].localPath = "/tmp/other-clone"
            }
            let count = repo.localPath == nil ? 3 : 5
            return DashboardSnapshot(repos: [RepoSnapshot(repo: repo, worktreeCount: count)])
        }

        await store.refresh()

        XCTAssertEqual(store.snapshot.repos.first?.worktreeCount, 5)
    }

    func testObservesEditsWhileAnEarlierSettingsChangeIsFetching() async {
        let settings = makeSettings()
        let initial = XCTestExpectation(description: "Initial fetch")
        let fetching = XCTestExpectation(description: "Fetching added repo")
        let edited = XCTestExpectation(description: "Rename applied before fetch finished")
        let (pause, resume) = AsyncStream<Void>.makeStream()
        let store = PRStore(settings: settings) { repos in
            if repos.count == 1 {
                initial.fulfill()
            } else {
                fetching.fulfill()
                for await _ in pause {}
            }
            return DashboardSnapshot(repos: repos.map { RepoSnapshot(repo: $0) })
        }
        store.start()
        await Self.waitFor(initial)
        settings.repos = [one, two]
        await Self.waitFor(fetching)

        withObservationTracking {
            _ = store.snapshot
        } onChange: {
            edited.fulfill()
        }
        settings.updateRepo(id: two.id, shortLabel: "BB", displayName: "Second")
        await Self.waitFor(edited)
        XCTAssertTrue(store.isRefreshing)
        XCTAssertEqual(store.snapshot.repos.last?.repo.displayName, "Second")
        let finished = XCTestExpectation(description: "Fetch finished")
        withObservationTracking {
            _ = store.isRefreshing
        } onChange: {
            finished.fulfill()
        }
        resume.finish()
        await Self.waitFor(finished)
        XCTAssertEqual(store.snapshot.repos.last?.repo.displayName, "Second")
    }

    private nonisolated static func waitFor(_ expectation: XCTestExpectation) async {
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 2)
        XCTAssertEqual(result, .completed)
    }

    func testFailedRefreshMarksKeptAndNewReposUntilTheNextSuccess() async throws {
        let settings = makeSettings()
        let fetchedAt = Date(timeIntervalSince1970: 1)
        let pull = PullRequest(
            repoID: one.id, number: 1, title: "PR",
            url: try XCTUnwrap(URL(string: "https://github.com/octocat/one/pull/1")),
            isDraft: false, authorLogin: "octocat"
        )
        var requests = 0
        let store = PRStore(settings: settings) { repos in
            requests += 1
            if requests == 2 { throw GitHubError.ghNotFound }
            return DashboardSnapshot(
                repos: repos.map { RepoSnapshot(repo: $0, pullRequests: $0.id == self.one.id ? [pull] : []) },
                fetchedAt: fetchedAt
            )
        }
        await store.refresh()
        settings.repos = [one, two]
        await store.refresh()

        let message = GitHubError.ghNotFound.localizedDescription
        XCTAssertEqual(store.snapshot.repos.map(\.error), [message, message])
        XCTAssertEqual(store.snapshot.repos.map { $0.visibleCount(includeDependabot: true) }, [1, nil])
        XCTAssertEqual(store.snapshot.fetchedAt, fetchedAt)

        await store.refresh()
        XCTAssertFalse(store.snapshot.hasErrors)
        XCTAssertNil(store.lastError)
    }

    func testRemovingLastRepoDuringFetchClearsTheDashboard() async {
        let settings = makeSettings()
        let store = PRStore(settings: settings) { _ in
            settings.repos = []
            throw GitHubError.ghNotFound
        }

        await store.refresh()

        XCTAssertTrue(store.snapshot.repos.isEmpty)
        XCTAssertNil(store.lastError)
        XCTAssertFalse(store.isRefreshing)
    }
}
