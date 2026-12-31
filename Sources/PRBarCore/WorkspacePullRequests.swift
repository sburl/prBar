import Foundation

/// A branch in a GitHub repository. Repository names compare
/// case-insensitively (as on GitHub); branch names are case-sensitive.
public struct WorkspaceBranch: Hashable, Sendable {
    /// `owner/name`
    public let repository: String
    public let branch: String

    public init(repository: String, branch: String) {
        self.repository = repository
        self.branch = branch
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.repository.lowercased() == rhs.repository.lowercased() && lhs.branch == rhs.branch
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(repository.lowercased())
        hasher.combine(branch)
    }
}

public struct WorkspacePR: Sendable, Equatable {
    public let number: Int
    public let title: String
    public let url: URL
    public let isDraft: Bool
}

extension GitHubClient {
    private static let workspaceBranchesPerQuery = 50

    /// Open PRs whose head is the given branch in the same repository (never a fork).
    ///
    /// An empty array means GitHub confirmed there is no PR; a missing key means
    /// the lookup was unavailable. Throws only if every batch fails or on cancellation.
    public func workspacePullRequests(
        for branches: [WorkspaceBranch]
    ) async throws -> [WorkspaceBranch: [WorkspacePR]] {
        let grouped = Dictionary(grouping: Set(branches).filter(\.isQueryable)) {
            $0.repository.lowercased()
        }
        let ordered = grouped.sorted { $0.key < $1.key }
            .flatMap { $0.value.sorted { $0.branch < $1.branch } }

        var found: [WorkspaceBranch: [WorkspacePR]] = [:]
        var firstError: (any Error)?
        var anySucceeded = false
        for start in stride(from: 0, to: ordered.count, by: Self.workspaceBranchesPerQuery) {
            try Task.checkCancellation()
            let end = min(start + Self.workspaceBranchesPerQuery, ordered.count)
            do {
                let batch = try await fetchWorkspaceBatch(Array(ordered[start..<end]))
                found.merge(batch) { _, new in new }
                anySucceeded = true
            } catch {
                firstError = firstError ?? error
            }
        }
        try Task.checkCancellation()
        if let firstError, !anySucceeded { throw firstError }
        return found
    }

    private func fetchWorkspaceBatch(
        _ branches: [WorkspaceBranch]
    ) async throws -> [WorkspaceBranch: [WorkspacePR]] {
        let repos = Dictionary(grouping: branches) { $0.repository.lowercased() }
            .sorted { $0.key < $1.key }

        // Names travel as variables (`-f` sends raw strings), never in the query text.
        var declarations: [String] = []
        var variables: [String] = []
        var selections: [String] = []
        var aliases: [(repo: String, pulls: String, branch: WorkspaceBranch)] = []
        func variable(_ name: String, _ value: String) {
            declarations.append("$\(name): String!")
            variables += ["-f", "\(name)=\(value)"]
        }

        for (r, group) in repos.enumerated() {
            let parts = group.key.split(separator: "/")
            variable("o\(r)", String(parts[0]))
            variable("n\(r)", String(parts[1]))
            var fields = "nameWithOwner"
            for branch in group.value {
                let alias = "b\(aliases.count)"
                variable(alias, branch.branch)
                fields += """
                 \(alias): pullRequests(states: OPEN, first: 100, headRefName: $\(alias)) { \
                pageInfo { hasNextPage } \
                nodes { number title url isDraft headRefName headRepository { nameWithOwner } } }
                """
                aliases.append(("r\(r)", alias, branch))
            }
            selections.append("r\(r): repository(owner: $o\(r), name: $n\(r)) { \(fields) }")
        }

        let query = "query(\(declarations.joined(separator: ", "))) { \(selections.joined(separator: " ")) }"
        let result = try await runner.run(
            executable: ghURL,
            arguments: ["api", "graphql", "-f", "query=\(query)"] + variables,
            environment: environment
        )
        // gh exits non-zero on any GraphQL error, even when stdout has partial data.
        guard let data = (try? JSONDecoder().decode(WorkspaceResponse.self, from: result.stdout))?.data else {
            if result.exitCode != 0 {
                throw GitHubError.commandFailed(exitCode: result.exitCode, stderr: result.stderrString)
            }
            throw GitHubError.invalidJSON("unexpected GraphQL response shape")
        }

        var found: [WorkspaceBranch: [WorkspacePR]] = [:]
        for alias in aliases {
            guard let repo = data[alias.repo] ?? nil, let pulls = repo.pulls[alias.pulls] else { continue }
            // More pages means the list is incomplete, so don't report it as fact.
            guard !pulls.pageInfo.hasNextPage else { continue }
            // Compare with GitHub's canonical name so renamed repositories still match.
            found[alias.branch] = pulls.nodes.filter {
                $0.headRefName == alias.branch.branch
                    && $0.headRepository?.nameWithOwner.lowercased() == repo.nameWithOwner.lowercased()
            }.map {
                WorkspacePR(number: $0.number, title: $0.title, url: $0.url, isDraft: $0.isDraft)
            }
        }
        return found
    }
}

private extension WorkspaceBranch {
    var isQueryable: Bool {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && !branch.isEmpty
    }
}

private struct WorkspaceResponse: Decodable {
    let data: [String: WorkspaceRepo?]?
}

private struct WorkspaceRepo: Decodable {
    struct Pulls: Decodable {
        struct PageInfo: Decodable { let hasNextPage: Bool }
        let pageInfo: PageInfo
        let nodes: [Node]
    }

    struct Node: Decodable {
        struct Head: Decodable { let nameWithOwner: String }
        let number: Int
        let title: String
        let url: URL
        let isDraft: Bool
        let headRefName: String
        let headRepository: Head?
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    let nameWithOwner: String
    /// Keyed by branch alias; null or malformed connections are left out.
    let pulls: [String: Pulls]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        nameWithOwner = try container.decode(String.self, forKey: Key(stringValue: "nameWithOwner"))
        var pulls: [String: Pulls] = [:]
        for key in container.allKeys where key.stringValue != "nameWithOwner" {
            pulls[key.stringValue] = try? container.decode(Pulls.self, forKey: key)
        }
        self.pulls = pulls
    }
}
