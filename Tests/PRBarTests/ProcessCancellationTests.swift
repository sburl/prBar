import Darwin
import Foundation
import XCTest
@testable import PRBarCore

final class ProcessCancellationTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessCancellationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testCancellationBeforeLaunchDoesNotRunProcess() async throws {
        let marker = directory.appendingPathComponent("marker")
        let task = shell("touch '\(marker.path)'", cancelFirst: true)
        await assertCancelled(task)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCancellationStopsRunningProcessPromptly() async throws {
        let task = shell("echo $$ > \(pidPath); exec sleep 30")
        let pid = try await recordedPID()
        let start = ContinuousClock.now
        task.cancel()
        await assertCancelled(task)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        try await assertGone(pid)
    }

    func testCancellationKillsProcessIgnoringSIGTERM() async throws {
        let task = shell("trap '' TERM; echo $$ > \(pidPath); while :; do sleep 1; done")
        let pid = try await recordedPID()
        let start = ContinuousClock.now
        task.cancel()
        await assertCancelled(task)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        try await assertGone(pid)
    }

    func testCancellationStopsDescendantHoldingPipesAfterParentExits() async throws {
        let task = shell("sleep 30 & echo $! > \(pidPath); exit 0")
        let pid = try await recordedPID()
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        task.cancel()
        await assertCancelled(task)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        try await assertGone(pid)
    }

    func testPipesHeldOutsideProcessGroupDoNotDelayCancellation() async throws {
        // setsid moves the descendant out of our group: it must neither block us nor be killed.
        let script = "/usr/bin/perl -MPOSIX -e 'POSIX::setsid(); print STDOUT q(); "
            + "open(F, q(>), $ARGV[0]); print F qq($$\\n); close F; sleep 30' \(pidPath) & wait"
        let task = shell(script)
        let pid = try await recordedPID()
        defer { kill(pid, SIGKILL) }
        let start = ContinuousClock.now
        task.cancel()
        await assertCancelled(task)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(kill(pid, 0), 0)
    }

    func testTimeoutThrowsAndStopsProcess() async throws {
        let timeout = Duration.seconds(1)
        let start = ContinuousClock.now
        do {
            _ = try await shell("echo $$ > \(pidPath); exec sleep 30", timeout: timeout).value
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(
                error as? ProcessRunnerError,
                .timedOut(executable: "/bin/sh", timeout: timeout)
            )
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(6))
        try await assertGone(try await recordedPID())
    }

    func testTimeoutAppliesWhenOnlyInheritedPipesRemain() async throws {
        let start = ContinuousClock.now
        do {
            _ = try await shell("sleep 30 &", timeout: .seconds(1)).value
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error is ProcessRunnerError, "\(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(6))
    }

    func testCancellationLeavesConcurrentRunAlone() async throws {
        let survivor = shell("sleep 1; echo done")
        let task = shell("echo $$ > \(pidPath); exec sleep 30")
        _ = try await recordedPID()
        task.cancel()
        await assertCancelled(task)
        let result = try await survivor.value
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, Data("done\n".utf8))
    }

    func testCancellationRacingCompletionAlwaysResumes() async throws {
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                let task = shell("exit 0")
                group.addTask {
                    try? await Task.sleep(for: .microseconds(index * 200))
                    task.cancel()
                    do {
                        let result = try await task.value
                        XCTAssertEqual(result.exitCode, 0)
                    } catch {
                        XCTAssertTrue(error is CancellationError, "\(error)")
                    }
                }
            }
        }
    }

    func testDrainsLargeOutputOnBothStreams() async throws {
        let result = try await shell(
            "head -c 5000000 /dev/zero & head -c 5000000 /dev/zero >&2; wait; exit 3"
        ).value
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.stdout.count, 5_000_000)
        XCTAssertEqual(result.stderr.count, 5_000_000)
    }

    func testMissingExecutableThrows() async {
        do {
            _ = try await FoundationProcessRunner().run(
                executable: directory.appendingPathComponent("missing"), arguments: [], environment: [:]
            )
            XCTFail("Expected a launch error")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ENOENT)
        }
    }

    // MARK: - Helpers

    private var pidPath: String { directory.appendingPathComponent("pid").path }

    private func shell(
        _ script: String,
        timeout: Duration = .seconds(60),
        cancelFirst: Bool = false
    ) -> Task<ProcessResult, any Error> {
        Task {
            if cancelFirst { withUnsafeCurrentTask { $0?.cancel() } }
            return try await FoundationProcessRunner(timeout: timeout).run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script],
                environment: ["PATH": "/usr/bin:/bin"]
            )
        }
    }

    private func assertCancelled(
        _ task: Task<ProcessResult, any Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await task.value
            XCTFail("Expected cancellation", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    private func recordedPID() async throws -> pid_t {
        for _ in 0..<500 {
            if let text = try? String(contentsOfFile: pidPath, encoding: .utf8), text.hasSuffix("\n"),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private func assertGone(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<250 {
            if kill(pid, 0) != 0, errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Process \(pid) is still alive", file: file, line: line)
    }
}
