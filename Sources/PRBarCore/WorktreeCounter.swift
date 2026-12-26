import Foundation

/// Counts linked git worktrees for a tracked repo's local clone.
public struct WorktreeCounter: Sendable {
    public var runner: any ProcessRunning
    public var gitURL: URL
    public var searchRoots: [URL]

    public init(
        runner: any ProcessRunning = FoundationProcessRunner(),
        gitURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        searchRoots: [URL] = WorktreeCounter.defaultSearchRoots()
    ) {
        self.runner = runner
        self.gitURL = gitURL
        self.searchRoots = searchRoots
    }

    public static func defaultSearchRoots(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            home.appendingPathComponent("developer"),
            home.appendingPathComponent("Developer"),
        ]
    }

    /// Resolve Git's fetch URL locally, including config includes and insteadOf rules.
    public func githubRepo(at clone: URL) async -> TrackedRepo? {
        guard let result = try? await runner.run(
            executable: gitURL,
            arguments: ["-C", clone.path, "remote", "get-url", "origin"],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        ), result.exitCode == 0, let origin = String(data: result.stdout, encoding: .utf8) else {
            return nil
        }
        return Self.githubRepo(fromOrigin: origin)
    }

    public static func githubRepo(fromOrigin origin: String) -> TrackedRepo? {
        let remote = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let scpPrefix = "git@github.com:"
        let path: String
        if remote.lowercased().hasPrefix(scpPrefix) {
            path = String(remote.dropFirst(scpPrefix.count))
        } else {
            guard let url = URL(string: remote),
                  ["https", "ssh"].contains(url.scheme?.lowercased()),
                  url.host?.lowercased() == "github.com" else { return nil }
            path = url.path
        }
        let slug = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard slug.split(separator: "/", omittingEmptySubsequences: false).count == 2 else { return nil }
        return try? TrackedRepo.parse(slug)
    }

    public func localCloneURL(
        for repo: TrackedRepo,
        fileManager: FileManager = .default
    ) async -> URL? {
        await localCloneURLs(for: [repo], fileManager: fileManager)[repo.id]
    }

    /// Share one shallow scan per dashboard refresh. Never guess based on a folder
    /// name alone, and never replace an explicit path, even when it is missing.
    func localCloneURLs(
        for repos: [TrackedRepo],
        fileManager: FileManager = .default
    ) async -> [String: URL] {
        var matches: [String: URL] = [:]
        var pending = Set<String>()
        for repo in repos {
            if let localPath = repo.localPath {
                let url = URL(fileURLWithPath: (localPath as NSString).expandingTildeInPath)
                if fileManager.fileExists(atPath: url.appendingPathComponent(".git").path) {
                    matches[repo.id] = url
                }
            } else {
                pending.insert(repo.id)
            }
        }
        guard !pending.isEmpty else { return matches }

        let names = Set(repos.map { $0.name.lowercased() })
        func priority(_ url: URL) -> (Int, String) {
            let name = url.lastPathComponent
            return (names.contains(name.lowercased()) ? 0 : 1, name)
        }
        var primary: [URL] = []
        var linked: [URL] = []
        var visited = Set<URL>()
        for root in searchRoots where visited.insert(root.resolvingSymlinksInPath()).inserted {
            guard let children = try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            ) else { continue }
            for child in children.sorted(by: { priority($0) < priority($1) }) {
                var directory: ObjCBool = false
                guard fileManager.fileExists(
                    atPath: child.appendingPathComponent(".git").path, isDirectory: &directory
                ) else { continue }
                if directory.boolValue {
                    primary.append(child)
                } else {
                    linked.append(child)
                }
            }
        }

        // Prefer a primary checkout, then the canonical folder name. Query each
        // origin at most once, sequentially to bound the number of Git processes.
        for candidates in [primary, linked] {
            for clone in candidates {
                if pending.isEmpty { return matches }
                guard let repo = await githubRepo(at: clone), pending.contains(repo.id) else { continue }
                if clone.lastPathComponent.lowercased() == repo.name.lowercased() {
                    matches[repo.id] = clone
                    pending.remove(repo.id)
                } else if matches[repo.id] == nil {
                    matches[repo.id] = clone
                }
            }
            pending.subtract(matches.keys)
        }
        return matches
    }

    /// Linked worktrees (the main checkout is not counted). nil when no
    /// local clone was found or git failed.
    public func countLinkedWorktrees(for repo: TrackedRepo) async -> Int? {
        guard let clone = await localCloneURL(for: repo) else { return nil }
        return await countLinkedWorktrees(in: clone)
    }

    func countLinkedWorktrees(in clone: URL) async -> Int? {
        guard let result = try? await runner.run(
            executable: gitURL,
            arguments: ["-C", clone.path, "worktree", "list", "--porcelain"],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        ), result.exitCode == 0 else {
            return nil
        }
        let output = String(data: result.stdout, encoding: .utf8) ?? ""
        let checkouts = output
            .split(separator: "\n")
            .filter { $0.hasPrefix("worktree ") }
            .count
        return max(checkouts - 1, 0)
    }
}
