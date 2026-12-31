import Foundation

/// A checkout's commits compared with a branch as it is on GitHub right now.
public struct LiveComparison: Sendable {
    /// The branch compared with, such as `origin/main`.
    public let base: String
    public let ahead: Int
    public let behind: Int
}

extension GitHubClient {
    /// Compares HEAD with its upstream branch on origin, or with origin's default
    /// branch when it has none. Never fetches, and never sends HEAD to GitHub.
    ///
    /// Throws when exact counts aren't available, rather than using stale refs.
    public func liveComparison(for row: WorkspaceRow) async throws -> LiveComparison {
        guard let status = row.status else {
            throw Self.unavailable(row.error ?? "Git status is not available.")
        }
        guard let head = status.headOID else {
            throw Self.unavailable("This checkout has no commits yet.")
        }
        guard let repository = row.checkout?.repository else {
            throw Self.unavailable("origin is not a GitHub repository.")
        }

        let upstream = try await originUpstream(of: row.checkout?.branch, at: row.id)
        let live = try await liveBranch(upstream?.branch, in: repository)
        let base = "origin/\(live.name)"
        if live.oid == head { return LiveComparison(base: base, ahead: 0, behind: 0) }

        // Counts stop at the boundary of a shallow clone, so they would be wrong.
        let shallow = try await comparisonGit(at: row.id, ["rev-parse", "--is-shallow-repository"])
        guard shallow == "false" else {
            throw Self.unavailable("Can't count commits in a shallow clone.")
        }

        // Exact when the live commit is already on disk. Fails when it isn't.
        if let counts = try? await comparisonGit(
            at: row.id, ["rev-list", "--left-right", "--count", "\(head)...\(live.oid)", "--"]
        ) {
            let fields = counts.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            guard fields.count == 2 else { throw Self.unavailable("Could not read Git commit counts.") }
            return LiveComparison(base: base, ahead: fields[0], behind: fields[1])
        }
        try Task.checkCancellation()

        // Otherwise bridge the gap from a commit origin is known to have.
        var known: String?
        for ref in [upstream?.trackingRef, "refs/remotes/origin/\(live.name)", "refs/remotes/origin/HEAD"] {
            guard known == nil, let ref, !ref.isEmpty else { continue }
            known = try? await comparisonGit(
                at: row.id, ["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"]
            )
        }
        guard let known else {
            throw Self.unavailable("\(base) has never been fetched. Run git fetch to compare.")
        }
        let counts = try await bridgedCounts(
            head: head, known: known, live: live.oid, repository: repository, folder: row.id
        )
        return LiveComparison(base: base, ahead: counts.ahead, behind: counts.behind)
    }

    /// GitHub lists the commits between `known` and `live`; Git lists those between
    /// `known` and HEAD. Commits in both lists are shared, so they count for neither side.
    private func bridgedCounts(
        head: String, known: String, live: String, repository: String, folder: URL
    ) async throws -> (ahead: Int, behind: Int) {
        var pivot = known
        var page = try await compare(pivot, live, in: repository, page: 1)
        if page.behind > 0 {
            // The branch was force-pushed. Start from the last commit both versions share.
            pivot = page.mergeBase
            page = try await compare(pivot, live, in: repository, page: 1)
        }
        guard page.behind == 0 else { throw GitHubError.invalidJSON("inconsistent commit comparison") }

        let local = try await comparisonGit(
            at: folder, ["rev-list", "--left-right", "\(head)...\(pivot)", "--"]
        ).split(separator: "\n")
        let localOnly = Set(local.filter { $0.hasPrefix("<") }.map { String($0.dropFirst()) })
        let pivotOnly = local.count - localOnly.count

        var shared = 0
        if !localOnly.isEmpty {
            let maxPages = 10
            guard page.ahead <= maxPages * Self.comparePageSize else {
                throw Self.unavailable("Too many new commits to compare. Run git fetch first.")
            }
            var newCommits = Set(page.commits)
            var number = 1
            while newCommits.count < page.ahead, number < maxPages {
                try Task.checkCancellation()
                number += 1
                newCommits.formUnion(try await compare(pivot, live, in: repository, page: number).commits)
            }
            guard newCommits.count == page.ahead else {
                throw GitHubError.invalidJSON("incomplete commit comparison")
            }
            shared = newCommits.intersection(localOnly).count
        }
        return (localOnly.count - shared, pivotOnly + page.ahead - shared)
    }

    // MARK: - GitHub

    private static let comparePageSize = 100

    private func liveBranch(_ branch: String?, in repository: String) async throws -> (name: String, oid: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { throw Self.unavailable("origin is not a GitHub repository.") }
        var declarations = "$owner: String!, $name: String!"
        var field = "defaultBranchRef"
        var variables = ["-f", "owner=\(parts[0])", "-f", "name=\(parts[1])"]
        if let branch {
            declarations += ", $ref: String!"
            field = "ref(qualifiedName: $ref)"
            variables += ["-f", "ref=refs/heads/\(branch)"]
        }
        let query = "query(\(declarations)) { repository(owner: $owner, name: $name) { "
            + "branch: \(field) { name target { oid } } } }"
        let response: BranchResponse = try await comparisonGH(["graphql", "-f", "query=\(query)"] + variables)
        guard let repo = response.data.repository else {
            throw Self.unavailable("\(repository) was not found on GitHub.")
        }
        guard let found = repo.branch else {
            throw Self.unavailable(
                branch.map { "origin/\($0) no longer exists on GitHub." } ?? "\(repository) has no default branch."
            )
        }
        guard Self.isOID(found.target.oid) else { throw GitHubError.invalidJSON("unexpected commit ID") }
        return (branch ?? found.name, found.target.oid)
    }

    private func compare(
        _ base: String, _ live: String, in repository: String, page: Int
    ) async throws -> ComparePage {
        let result: ComparePage = try await comparisonGH([
            "repos/\(repository)/compare/\(base)...\(live)?per_page=\(Self.comparePageSize)&page=\(page)",
            "--jq", "{ahead: .ahead_by, behind: .behind_by, mergeBase: .merge_base_commit.sha, commits: [.commits[].sha]}",
        ])
        guard Self.isOID(result.mergeBase) else { throw GitHubError.invalidJSON("unexpected commit ID") }
        return result
    }

    private func comparisonGH<Response: Decodable>(_ arguments: [String]) async throws -> Response {
        let result = try await runner.run(
            executable: ghURL, arguments: ["api"] + arguments, environment: environment
        )
        guard result.exitCode == 0 else {
            throw GitHubError.commandFailed(exitCode: result.exitCode, stderr: result.stderrString)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: result.stdout)
        } catch {
            throw GitHubError.invalidJSON("unexpected comparison response")
        }
    }

    private static func isOID(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    // MARK: - Local Git

    /// nil when the branch tracks nothing, a local branch, or another remote.
    private func originUpstream(
        of branch: String?, at folder: URL
    ) async throws -> (branch: String, trackingRef: String)? {
        guard let branch else { return nil }
        let output = try await comparisonGit(at: folder, [
            "for-each-ref", "--format=%(upstream:remotename) %(upstream:remoteref) %(upstream)",
            "refs/heads/\(branch)",
        ])
        let fields = output.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let prefix = "refs/heads/"
        guard fields.count >= 2, fields[0] == "origin", fields[1].hasPrefix(prefix) else { return nil }
        return (String(fields[1].dropFirst(prefix.count)), fields.count > 2 ? fields[2] : "")
    }

    private func comparisonGit(at folder: URL, _ arguments: [String]) async throws -> String {
        let result = try await runner.run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", folder.path, "--no-optional-locks"] + arguments,
            // Without this, a partial clone may fetch a missing commit by itself.
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_NO_LAZY_FETCH": "1"]
        )
        guard result.exitCode == 0 else {
            throw Self.unavailable("Could not compare Git commits for \(folder.path).")
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unavailable(_ message: String) -> PRBarConfigError {
        .unreadable(message)
    }
}

private struct BranchResponse: Decodable {
    struct Payload: Decodable { let repository: Repository? }
    struct Repository: Decodable { let branch: Branch? }
    struct Branch: Decodable {
        struct Target: Decodable { let oid: String }
        let name: String
        let target: Target
    }
    let data: Payload
}

private struct ComparePage: Decodable {
    let ahead: Int
    let behind: Int
    let mergeBase: String
    let commits: [String]
}
