import Foundation
import Observation
import PRBarCore

@MainActor
@Observable
final class PRStore {
    private(set) var snapshot: DashboardSnapshot
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    let settings: SettingsStore
    private let fetchDashboard: @MainActor ([TrackedRepo]) async throws -> DashboardSnapshot
    private var timer: Timer?

    init(
        settings: SettingsStore,
        fetchDashboard: @escaping @MainActor ([TrackedRepo]) async throws -> DashboardSnapshot = { repos in
            try await GitHubClient().fetchDashboard(repos: repos, worktreeCounter: WorktreeCounter())
        }
    ) {
        self.settings = settings
        self.fetchDashboard = fetchDashboard
        snapshot = DashboardSnapshot(repos: settings.repos.map { RepoSnapshot(repo: $0) })
    }

    func start() {
        observeSettings()
        Task { await refresh() }
        restartTimer()
    }

    func restartTimer() {
        timer?.invalidate()
        timer = nil
        let interval = settings.refreshInterval
        guard interval > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }
        timer.tolerance = min(15, interval / 4)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        // Edits during a fetch collapse into one request for the latest repo set.
        // Reordering or renaming a repo only changes how we present the data.
        while !settings.repos.isEmpty {
            let requested = settings.repos
            do {
                let next = try await fetchDashboard(requested)
                guard matchesSettings(requested) else { continue }
                snapshot = applyingSettings(to: next)
                lastError = snapshot.repos.compactMap(\.error).first
            } catch {
                guard matchesSettings(requested) else { continue }
                // Keep the last PRs, but mark every row so old or missing
                // results don't look like a successful refresh.
                let message = error.localizedDescription
                var failed = applyingSettings(to: snapshot)
                for index in failed.repos.indices {
                    failed.repos[index].error = message
                }
                snapshot = failed
                lastError = message
            }
            return
        }
        snapshot = .empty
        lastError = nil
    }

    private func observeSettings() {
        withObservationTracking {
            _ = settings.repos
            _ = settings.refreshInterval
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Observation is one-shot. Re-arm before suspending for GitHub.
                self.observeSettings()
                self.restartTimer()
                let needsFetch = !self.matchesSettings(self.snapshot.repos.map(\.repo))
                self.snapshot = self.applyingSettings(to: self.snapshot)
                if needsFetch {
                    await self.refresh()
                }
            }
        }
    }

    private func matchesSettings(_ repos: [TrackedRepo]) -> Bool {
        func pathsByID(_ repos: [TrackedRepo]) -> [String: String?] {
            Dictionary(repos.map { ($0.id, $0.localPath) }, uniquingKeysWith: { first, _ in first })
        }
        return pathsByID(repos) == pathsByID(settings.repos)
    }

    private func applyingSettings(to source: DashboardSnapshot) -> DashboardSnapshot {
        let byID = Dictionary(source.repos.map { ($0.repo.id, $0) }, uniquingKeysWith: { first, _ in first })
        let repos = settings.repos.map { repo in
            var existing = byID[repo.id] ?? RepoSnapshot(repo: repo)
            existing.repo = repo
            return existing
        }
        return DashboardSnapshot(repos: repos, fetchedAt: source.fetchedAt)
    }
}
