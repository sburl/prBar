import Foundation

public enum InboxCIStatus: Equatable, Sendable {
    case passing, failing, pending, none

    init(rollupState: String?) {
        switch rollupState {
        case "SUCCESS": self = .passing
        case "FAILURE", "ERROR": self = .failing
        case "PENDING", "EXPECTED": self = .pending
        default: self = .none
        }
    }
}

public enum InboxFilter: String, CaseIterable, Sendable {
    case all = "All open"
    case reviewRequested = "Needs my review"
    case failingCI = "Failing CI"
}

public struct InboxItem: Equatable, Sendable, Identifiable {
    public var id: URL { pullRequest.url }
    public let repo: TrackedRepo
    public let pullRequest: PullRequest
    public let updatedAt: Date
    public let ci: InboxCIStatus
    /// The viewer, or a team they belong to, has a pending review request.
    public internal(set) var viewerReviewRequested: Bool

    public func matches(_ filter: InboxFilter) -> Bool {
        switch filter {
        case .all: true
        case .reviewRequested: viewerReviewRequested
        case .failingCI: ci == .failing
        }
    }

    /// Every word must appear in the title, number, author or repository.
    public func matches(search: String) -> Bool {
        let fields = [
            pullRequest.title, "#\(pullRequest.number)", pullRequest.authorLogin,
            repo.fullName, repo.displayName,
        ]
        return search.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            fields.contains { $0.localizedCaseInsensitiveContains(word) }
        }
    }
}

public struct InboxRepoResult: Equatable, Sendable {
    public let repo: TrackedRepo
    public var items: [InboxItem] = []
    /// Set when the repository failed or its results may be incomplete.
    public var problem: String?
    /// False when not even the first page could be read.
    public var loaded = false
}

public struct InboxSnapshot: Equatable, Sendable {
    public var results: [InboxRepoResult]

    public init(results: [InboxRepoResult] = []) {
        self.results = results
    }

    /// All repositories together, most recently updated first.
    public var items: [InboxItem] {
        var seen = Set<URL>()
        return results.flatMap(\.items)
            .filter { seen.insert($0.id).inserted }
            .sorted { ($0.updatedAt, $0.id.absoluteString) > ($1.updatedAt, $1.id.absoluteString) }
    }

    public var problems: [InboxRepoResult] {
        results.filter { $0.problem != nil }
    }

    /// Keeps the last known pull requests of repositories that failed to load this time.
    public func retainingItems(from previous: InboxSnapshot) -> InboxSnapshot {
        var copy = self
        for index in copy.results.indices where !copy.results[index].loaded {
            guard let old = previous.results.first(where: { $0.repo.id == copy.results[index].repo.id }),
                  !old.items.isEmpty else { continue }
            copy.results[index].items = old.items
            let problem = copy.results[index].problem ?? "Could not refresh"
            let note = "Showing earlier results. "
            copy.results[index].problem = problem.hasPrefix(note) ? problem : note + problem
        }
        return copy
    }
}

extension GitHubClient {
    private static let inboxConcurrency = 4

    /// Every open pull request in the given repositories. Failures are reported
    /// per repository so one bad repository never hides the others.
    public func fetchInbox(repos: [TrackedRepo]) async -> InboxSnapshot {
        var seen = Set<String>()
        let unique = repos.filter { seen.insert($0.id).inserted }
        return await withTaskGroup(of: (Int, InboxRepoResult).self) { group in
            var results = unique.map { InboxRepoResult(repo: $0) }
            var pending = unique.enumerated().makeIterator()
            func startNext() {
                guard let (index, repo) = pending.next() else { return }
                group.addTask { (index, await fetchInboxRepo(repo)) }
            }
            for _ in 0..<Self.inboxConcurrency { startNext() }
            while let (index, result) = await group.next() {
                results[index] = result
                startNext()
            }
            return InboxSnapshot(results: results)
        }
    }

    private func fetchInboxRepo(_ repo: TrackedRepo) async -> InboxRepoResult {
        var result = InboxRepoResult(repo: repo)
        var teamCandidates = Set<URL>()
        var canonicalName = repo.fullName
        var numbers = Set<Int>()

        do {
            var cursor: String?
            repeat {
                try Task.checkCancellation()
                let (data, warning) = try await inboxQuery(
                    Self.inboxPullsQuery,
                    variables: ["owner": repo.owner, "name": repo.name, "after": cursor],
                    as: InboxPullsData.self
                )
                guard let node = data.repository else {
                    throw InboxError(message: warning ?? "Repository not found or inaccessible")
                }
                result.loaded = true
                result.problem = result.problem ?? warning
                canonicalName = node.nameWithOwner

                for pull in node.pullRequests.nodes.compactMap({ $0 }) where numbers.insert(pull.number).inserted {
                    let requests = pull.reviewRequests?.nodes?.compactMap { $0 } ?? []
                    let direct = requests.contains {
                        $0.requestedReviewer?.login?.lowercased() == data.viewer.login.lowercased()
                    }
                    // A null reviewer is a team this token is not allowed to see.
                    if !direct, requests.contains(where: {
                        $0.requestedReviewer == nil || $0.requestedReviewer?.kind == "Team"
                    }) {
                        teamCandidates.insert(pull.url)
                    }
                    result.items.append(pull.item(repo: repo, reviewRequested: direct))
                }

                let page = node.pullRequests.pageInfo
                guard page.hasNextPage else { break }
                guard let next = page.endCursor, next != cursor else {
                    throw InboxError(message: "GitHub returned an invalid page cursor")
                }
                cursor = next
            } while true
        } catch {
            result.problem = result.loaded
                ? "Some pull requests are missing. \(error.localizedDescription)"
                : error.localizedDescription
        }

        // Only search knows whether the viewer belongs to a requested team.
        if !teamCandidates.isEmpty {
            do {
                let requested = try await searchReviewRequests(repository: canonicalName)
                for index in result.items.indices where teamCandidates.contains(result.items[index].id) {
                    result.items[index].viewerReviewRequested = requested.contains(result.items[index].id)
                }
            } catch {
                let note = "Team review requests are unavailable. \(error.localizedDescription)"
                result.problem = [result.problem, note].compactMap { $0 }.joined(separator: " ")
            }
        }
        return result
    }

    private func searchReviewRequests(repository: String) async throws -> Set<URL> {
        var urls = Set<URL>()
        var cursor: String?
        while true {
            try Task.checkCancellation()
            let (data, warning) = try await inboxQuery(
                Self.inboxSearchQuery,
                variables: ["search": "repo:\(repository) is:pr is:open review-requested:@me", "after": cursor],
                as: InboxSearchData.self
            )
            if let warning { throw InboxError(message: warning) }
            urls.formUnion(data.search.nodes.compactMap { $0?.url })
            guard data.search.pageInfo.hasNextPage else { return urls }
            guard let next = data.search.pageInfo.endCursor, next != cursor else {
                throw InboxError(message: "GitHub returned an invalid page cursor")
            }
            cursor = next
        }
    }

    /// Returns the data plus the first GraphQL error, since GitHub can send both.
    private func inboxQuery<T: Decodable>(
        _ query: String,
        variables: [String: String?],
        as type: T.Type
    ) async throws -> (data: T, warning: String?) {
        let fields = variables.sorted { $0.key < $1.key }.flatMap { key, value in
            value.map { ["-f", "\(key)=\($0)"] } ?? []
        }
        let result = try await runner.run(
            executable: ghURL,
            arguments: ["api", "graphql", "-f", "query=\(query)"] + fields,
            environment: environment
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let response = try decoder.decode(InboxResponse<T>.self, from: result.stdout)
            let warning = response.errors?.first?.message
            if let data = response.data { return (data, warning) }
            if let warning { throw InboxError(message: warning) }
        } catch let error as DecodingError {
            if result.exitCode == 0 { throw GitHubError.invalidJSON(error.localizedDescription) }
        }
        if result.exitCode != 0 {
            throw GitHubError.commandFailed(exitCode: result.exitCode, stderr: result.stderrString)
        }
        throw GitHubError.invalidJSON("unexpected GraphQL response shape")
    }

    private static let inboxPullsQuery = """
    query($owner: String!, $name: String!, $after: String) { \
    viewer { login } \
    repository(owner: $owner, name: $name) { nameWithOwner \
    pullRequests(states: OPEN, first: 50, after: $after, orderBy: {field: CREATED_AT, direction: DESC}) { \
    pageInfo { hasNextPage endCursor } \
    nodes { number title url isDraft createdAt updatedAt author { login } reviewDecision \
    statusCheckRollup { state } \
    reviewRequests(first: 100) { nodes { requestedReviewer { __typename ... on User { login } } } } } } } }
    """

    private static let inboxSearchQuery = """
    query($search: String!, $after: String) { \
    search(query: $search, type: ISSUE, first: 100, after: $after) { \
    pageInfo { hasNextPage endCursor } nodes { ... on PullRequest { url } } } }
    """
}

private struct InboxError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct InboxResponse<T: Decodable>: Decodable {
    struct Issue: Decodable { let message: String }
    let data: T?
    let errors: [Issue]?
}

private struct InboxPageInfo: Decodable {
    let hasNextPage: Bool
    let endCursor: String?
}

private struct InboxSearchData: Decodable {
    struct Search: Decodable {
        struct Node: Decodable { let url: URL? }
        let pageInfo: InboxPageInfo
        let nodes: [Node?]
    }
    let search: Search
}

private struct InboxPullsData: Decodable {
    struct Actor: Decodable { let login: String }
    struct Repository: Decodable {
        let nameWithOwner: String
        let pullRequests: Pulls
    }
    struct Pulls: Decodable {
        let pageInfo: InboxPageInfo
        let nodes: [Pull?]
    }
    struct Pull: Decodable {
        struct Rollup: Decodable { let state: String }
        struct Requests: Decodable { let nodes: [Request?]? }
        struct Request: Decodable { let requestedReviewer: Reviewer? }
        struct Reviewer: Decodable {
            let kind: String
            let login: String?
            enum CodingKeys: String, CodingKey { case kind = "__typename", login }
        }

        let number: Int
        let title: String
        let url: URL
        let isDraft: Bool
        let createdAt: Date
        let updatedAt: Date
        let author: Actor?
        let reviewDecision: String?
        let statusCheckRollup: Rollup?
        let reviewRequests: Requests?

        func item(repo: TrackedRepo, reviewRequested: Bool) -> InboxItem {
            InboxItem(
                repo: repo,
                pullRequest: PullRequest(
                    repoID: repo.id, number: number, title: title, url: url, isDraft: isDraft,
                    authorLogin: author?.login ?? "ghost", createdAt: createdAt,
                    reviewDecision: reviewDecision.flatMap(ReviewDecision.init(rawValue:))
                ),
                updatedAt: updatedAt,
                ci: InboxCIStatus(rollupState: statusCheckRollup?.state),
                viewerReviewRequested: reviewRequested
            )
        }
    }

    let viewer: Actor
    let repository: Repository?
}
