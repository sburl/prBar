import Foundation

/// Local Git state of one checkout, compared with refs already on disk (never fetched).
public struct WorkspaceStatus: Sendable, Equatable {
    /// Staged, unstaged, conflicted, and untracked files. Ignored files are excluded.
    public let changedFiles: Int
    /// nil when there is nothing to compare with, which is not the same as zero.
    public let ahead: Int?
    public let behind: Int?
    /// nil when no upstream is configured or HEAD is detached. When this is set
    /// but `ahead` and `behind` are nil, the upstream is gone or HEAD is unborn.
    public let upstream: String?
    /// Committer date of HEAD, or nil before the first commit.
    public let lastCommit: Date?
    /// Full object ID of HEAD, or nil before the first commit.
    public let headOID: String?

    public init(
        changedFiles: Int, ahead: Int?, behind: Int?, upstream: String?, lastCommit: Date?,
        headOID: String? = nil
    ) {
        self.changedFiles = changedFiles
        self.ahead = ahead
        self.behind = behind
        self.upstream = upstream
        self.lastCommit = lastCommit
        self.headOID = headOID
    }
}

extension WorktreeCounter {
    public func status(at folder: URL) async throws -> WorkspaceStatus {
        // Flags override user config that would hide files or skip the comparison.
        let output = try await readGit(at: folder, [
            "status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all",
        ])
        guard let parsed = PorcelainStatus(output) else {
            throw Self.unreadableStatus(folder)
        }

        var lastCommit: Date?
        if let head = parsed.head {
            // Ask for the commit status reported, in case HEAD moved in between.
            let log = try await readGit(at: folder, [
                "log", "-1", "--no-show-signature", "--no-color", "--format=%ct", head, "--",
            ])
            let text = String(decoding: log, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let seconds = TimeInterval(text) else { throw Self.unreadableStatus(folder) }
            lastCommit = Date(timeIntervalSince1970: seconds)
        }
        return WorkspaceStatus(
            changedFiles: parsed.changedFiles, ahead: parsed.ahead, behind: parsed.behind,
            upstream: parsed.upstream, lastCommit: lastCommit, headOID: parsed.head
        )
    }

    /// Without optional locks, status can't rewrite the index or block another Git
    /// process. Disabling fsmonitor avoids starting its daemon or a repo's hook.
    private func readGit(at folder: URL, _ arguments: [String]) async throws -> Data {
        let result = try await runner.run(
            executable: gitURL,
            arguments: ["-C", folder.path, "--no-optional-locks", "-c", "core.fsmonitor=false"] + arguments,
            environment: ["PATH": GitHubClient.defaultEnvironment()["PATH"] ?? "/usr/bin:/bin",
                          "HOME": NSHomeDirectory(), "GIT_NO_LAZY_FETCH": "1"]
        )
        guard result.exitCode == 0 else {
            if result.stderrString.isEmpty { throw Self.unreadableStatus(folder) }
            throw PRBarConfigError.unreadable(result.stderrString)
        }
        return result.stdout
    }

    private static func unreadableStatus(_ folder: URL) -> PRBarConfigError {
        .unreadable("Could not read Git status for \(folder.path).")
    }
}

private struct PorcelainStatus {
    var changedFiles = 0
    var head: String?
    var upstream: String?
    var ahead: Int?
    var behind: Int?

    /// nil when the output isn't a complete porcelain v2 report.
    init?(_ output: Data) {
        var sawHead = false
        // Split bytes, since paths may contain newlines or invalid UTF-8.
        var records = output.split(separator: 0).makeIterator()
        while let record = records.next() {
            switch record.first {
            case UInt8(ascii: "1"), UInt8(ascii: "u"), UInt8(ascii: "?"):
                changedFiles += 1
            case UInt8(ascii: "2"):
                changedFiles += 1
                // A rename or copy is followed by its original path as a separate field.
                guard records.next() != nil else { return nil }
            case UInt8(ascii: "#"):
                let fields = String(decoding: record, as: UTF8.self)
                    .split(separator: " ", maxSplits: 2).map(String.init)
                guard fields.count == 3 else { continue }
                switch fields[1] {
                case "branch.oid":
                    sawHead = true
                    head = fields[2] == "(initial)" ? nil : fields[2]
                case "branch.upstream":
                    upstream = fields[2]
                case "branch.ab":
                    let counts = fields[2].split(separator: " ")
                    guard counts.count == 2, counts[0].hasPrefix("+"), counts[1].hasPrefix("-"),
                          let ahead = Int(counts[0].dropFirst()),
                          let behind = Int(counts[1].dropFirst()) else { return nil }
                    self.ahead = ahead
                    self.behind = behind
                default:
                    continue
                }
            default:
                continue
            }
        }
        guard sawHead else { return nil }
    }
}
