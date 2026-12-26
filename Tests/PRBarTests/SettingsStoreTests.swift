import XCTest
@testable import PRBar
import PRBarCore

@MainActor
final class SettingsStoreTests: XCTestCase {
    private func temporaryConfigURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("config.json")
    }

    func testManualRefreshSurvivesLaunchAndUnrelatedEdits() throws {
        let url = try temporaryConfigURL()
        try PRBarConfigFile.save(PRBarConfiguration(refreshInterval: 0), to: url)
        let settings = SettingsStore(fileURL: url)
        XCTAssertEqual(settings.refreshInterval, 0)
        settings.includeDependabot.toggle()
        XCTAssertEqual(try PRBarConfigFile.load(from: url).refreshInterval, 0)
    }

    func testUnreadableConfigurationIsPreservedAcrossMenuActions() throws {
        let url = try temporaryConfigURL()
        let original = Data(#"{"repos":["#.utf8)
        try original.write(to: url)
        let settings = SettingsStore(fileURL: url)
        XCTAssertNotNil(settings.loadError)
        settings.includeDependabot.toggle()
        settings.refreshInterval = 60
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testConfigRejectsDuplicateRepositoriesIgnoringCase() throws {
        let url = try temporaryConfigURL()
        let original = Data("""
            {"repos":[{"owner":"Example","name":"Repo"},{"owner":"example","name":"repo"}]}
            """.utf8)
        try original.write(to: url)
        let settings = SettingsStore(fileURL: url)
        XCTAssertTrue(settings.loadError?.contains("example/repo") == true)
        XCTAssertTrue(settings.repos.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testFailedSaveCanBeRetried() throws {
        let url = try temporaryConfigURL()
        try PRBarConfigFile.save(.empty, to: url)
        let settings = SettingsStore(fileURL: url)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        settings.refreshInterval = 60
        XCTAssertNotNil(settings.saveError)
        try FileManager.default.removeItem(at: url)
        settings.persist()
        XCTAssertNil(settings.saveError)
        XCTAssertEqual(try PRBarConfigFile.load(from: url).refreshInterval, 60)
    }
}
