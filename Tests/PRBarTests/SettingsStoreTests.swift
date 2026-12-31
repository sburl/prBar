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

    func testUnavailableLinkedConfigurationIsNotReplacedWithDefaults() throws {
        let url = try temporaryConfigURL()
        let target = url.deletingLastPathComponent().appendingPathComponent("unmounted.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let settings = SettingsStore(fileURL: url)
        XCTAssertNotNil(settings.loadError)
        settings.refreshInterval = 60
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), target.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testSavingThroughLinkUpdatesItsTarget() throws {
        let url = try temporaryConfigURL()
        let target = url.deletingLastPathComponent().appendingPathComponent("dotfiles.json")
        try PRBarConfigFile.save(.empty, to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let settings = SettingsStore(fileURL: url)
        settings.refreshInterval = 60
        XCTAssertNil(settings.saveError)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), target.path)
        XCTAssertEqual(try PRBarConfigFile.load(from: target).refreshInterval, 60)
    }

    func testInaccessibleConfigurationIsReportedAsLoadError() throws {
        let url = try temporaryConfigURL()
        let directory = url.deletingLastPathComponent()
        try PRBarConfigFile.save(.empty, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let settings = SettingsStore(fileURL: url)
        XCTAssertNotNil(settings.loadError)
        XCTAssertNotNil(settings.menuWarning)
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
        XCTAssertNotNil(settings.menuWarning)
        try FileManager.default.removeItem(at: url)
        settings.persist()
        XCTAssertNil(settings.saveError)
        XCTAssertNil(settings.menuWarning)
        XCTAssertEqual(try PRBarConfigFile.load(from: url).refreshInterval, 60)
    }
}
