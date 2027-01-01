import Foundation
import Observation
import PRBarCore

@MainActor
@Observable
final class SettingsStore {
    var includeDependabot: Bool {
        didSet { persist() }
    }

    var refreshInterval: TimeInterval {
        didSet { persist() }
    }

    var repos: [TrackedRepo] {
        didSet { persist() }
    }

    let loadError: String?
    private(set) var saveError: String?
    private let fileURL: URL

    /// Shown in the menu, where edits can fail while the Repos window is closed.
    var menuWarning: String? {
        if loadError != nil { return "Couldn’t load settings. Changes won’t be saved…" }
        if saveError != nil { return "Settings changes not saved…" }
        return nil
    }

    init(fileURL: URL = PRBarConfigFile.defaultURL()) {
        self.fileURL = fileURL
        let loaded: PRBarConfiguration
        do {
            loaded = try PRBarConfigFile.load(from: fileURL)
            loadError = nil
        } catch {
            loaded = .empty
            loadError = error.localizedDescription
        }
        includeDependabot = loaded.includeDependabotInCounts
        refreshInterval = loaded.refreshInterval >= 0 ? loaded.refreshInterval : PRBarConfiguration.empty.refreshInterval
        repos = loaded.repos

        if loadError == nil, !FileManager.default.fileExists(atPath: fileURL.path) {
            let legacy = UserDefaults.standard.object(forKey: "includeDependabot") as? Bool
            if let legacy {
                includeDependabot = legacy
            }
            persist()
        }
    }

    func addRepo(from raw: String, displayName: String = "", shortLabel: String = "") throws {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = shortLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        var configuration = currentConfiguration
        try configuration.addRepo(
            try TrackedRepo.parse(
                raw,
                shortLabel: label.isEmpty ? nil : label,
                displayName: name.isEmpty ? nil : name
            )
        )
        repos = configuration.repos
    }

    func removeRepos(at offsets: IndexSet) {
        var configuration = currentConfiguration
        configuration.removeRepos(at: offsets)
        repos = configuration.repos
    }

    func moveRepos(from offsets: IndexSet, to destination: Int) {
        var configuration = currentConfiguration
        configuration.moveRepos(from: offsets, to: destination)
        repos = configuration.repos
    }

    func updateRepo(id: String, shortLabel: String, displayName: String) {
        var configuration = currentConfiguration
        configuration.updateRepo(id: id, shortLabel: shortLabel, displayName: displayName)
        repos = configuration.repos
    }

    private var currentConfiguration: PRBarConfiguration {
        PRBarConfiguration(
            includeDependabotInCounts: includeDependabot,
            refreshInterval: refreshInterval,
            repos: repos
        )
    }

    func persist() {
        // Even menu actions must not replace a file we couldn't load.
        guard loadError == nil else { return }
        do {
            try PRBarConfigFile.save(currentConfiguration, to: fileURL)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}
