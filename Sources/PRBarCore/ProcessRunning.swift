import Darwin
import Foundation

public struct ProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

public protocol ProcessRunning: Sendable {
    func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws -> ProcessResult
}

public enum ProcessRunnerError: Error, Equatable, LocalizedError, Sendable {
    case timedOut(executable: String, timeout: Duration)

    public var errorDescription: String? {
        switch self {
        case let .timedOut(executable, timeout):
            "\(executable) did not finish within \(timeout)."
        }
    }
}

/// Runs a subprocess in its own process group, collecting stdout and stderr.
///
/// Cancelling the calling task throws `CancellationError`; exceeding `timeout` throws
/// `ProcessRunnerError.timedOut`. Either one stops the whole process group: SIGTERM first, then
/// SIGKILL after a short grace period. Neither waits for pipe EOF, so a descendant that escaped
/// the group while holding stdout or stderr cannot delay the caller.
public struct FoundationProcessRunner: ProcessRunning {
    public let timeout: Duration

    public init(timeout: Duration = .seconds(60)) {
        self.timeout = timeout
    }

    public func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws -> ProcessResult {
        let execution = ProcessExecution(
            executable: executable.path,
            arguments: arguments,
            environment: environment,
            timeout: timeout
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { execution.start($0) }
        } onCancel: {
            execution.cancel()
        }
    }
}

/// One subprocess run. All mutable state is confined to `queue`.
///
/// The child is reaped only here, and is signalled only before being reaped. Until then its pid
/// (and so its process group id) cannot be reused, so signals never reach unrelated processes.
private final class ProcessExecution: @unchecked Sendable {
    private static let killGrace = DispatchTimeInterval.milliseconds(500)

    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let timeout: Duration
    private let queue = DispatchQueue(label: "PRBar.ProcessExecution", qos: .userInitiated)

    private var continuation: CheckedContinuation<ProcessResult, any Error>?
    private var isCancelled = false
    private var stopError: (any Error)?
    private var pid: pid_t = 0
    private var hasExited = false
    private var output = [Data(), Data()]
    private var readers: [(any DispatchSourceRead)?] = [nil, nil]
    private var exitSource: (any DispatchSourceProcess)?
    private var timer: (any DispatchSourceTimer)?

    init(executable: String, arguments: [String], environment: [String: String], timeout: Duration) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.timeout = timeout
    }

    func start(_ continuation: CheckedContinuation<ProcessResult, any Error>) {
        queue.async { [self] in
            guard !isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            do {
                try launch()
                self.continuation = continuation
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            isCancelled = true
            stop(CancellationError())
        }
    }

    // MARK: - On `queue`

    private func launch() throws {
        let stdout = try PipeEnds()
        let stderr: PipeEnds
        do {
            stderr = try PipeEnds()
        } catch {
            stdout.closeAll()
            throw error
        }

        do {
            pid = try spawn(stdout: stdout.write, stderr: stderr.write)
        } catch {
            stdout.closeAll()
            stderr.closeAll()
            throw error
        }
        close(stdout.write)
        close(stderr.write)

        startReading(stdout.read, index: 0)
        startReading(stderr.read, index: 1)

        let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [self] in childExited() }
        self.exitSource = exitSource
        exitSource.activate()

        schedule(after: timeout.dispatchInterval) { [self] in
            stop(ProcessRunnerError.timedOut(executable: executable, timeout: timeout))
        }
    }

    private func spawn(stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        try check(posix_spawn_file_actions_addchdir_np(&actions, "/"))

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        var allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        try check(posix_spawnattr_setsigmask(&attributes, &noSignals))
        try check(posix_spawnattr_setsigdefault(&attributes, &allSignals))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var child: pid_t = 0
        try check(posix_spawn(&child, executable, &actions, &attributes, &argv, &envp))
        return child
    }

    private func check(_ code: Int32) throws {
        guard code != 0 else { return }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSFilePathErrorKey: executable])
    }

    private func startReading(_ descriptor: Int32, index: Int) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setEventHandler { [self] in readAvailable(descriptor, index: index) }
        reader.setCancelHandler { close(descriptor) }
        readers[index] = reader
        reader.activate()
    }

    /// One read per event, so the two streams, cancellation and the timer take turns.
    private func readAvailable(_ descriptor: Int32, index: Int) {
        guard let reader = readers[index] else { return }
        let count = withUnsafeTemporaryAllocation(byteCount: 65536, alignment: 1) { buffer in
            let count = read(descriptor, buffer.baseAddress, buffer.count)
            if count > 0 { output[index].append(contentsOf: buffer[..<count]) }
            return count
        }
        if count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR)) { return }
        reader.cancel()
        readers[index] = nil
        completeIfDone()
    }

    private func childExited() {
        guard !hasExited else { return }
        hasExited = true
        exitSource?.cancel()
        exitSource = nil

        if let stopError {
            // The leader is gone; do not leave stragglers from its group behind.
            kill(-pid, SIGKILL)
            _ = reap()
            finish(.failure(stopError))
        } else {
            completeIfDone()
        }
    }

    private func completeIfDone() {
        guard continuation != nil, stopError == nil, hasExited,
              readers.allSatisfy({ $0 == nil }) else { return }
        guard let exitCode = reap() else {
            finish(.failure(POSIXError(.ECHILD)))
            return
        }
        finish(.success(ProcessResult(exitCode: exitCode, stdout: output[0], stderr: output[1])))
    }

    private func stop(_ error: any Error) {
        guard continuation != nil, stopError == nil else { return }
        stopError = error

        if hasExited {
            // Only descendants holding the pipes remain. The unreaped leader still pins the group id.
            kill(-pid, SIGKILL)
            _ = reap()
            finish(.failure(error))
            return
        }

        kill(-pid, SIGTERM)
        schedule(after: Self.killGrace) { [self] in
            guard !hasExited else { return }
            kill(-pid, SIGKILL)
            // Do not make the caller wait for the kernel; `exitSource` still reaps the child.
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<ProcessResult, any Error>) {
        timer?.cancel()
        timer = nil
        for index in readers.indices {
            readers[index]?.cancel()
            readers[index] = nil
        }
        output = [Data(), Data()]
        continuation?.resume(with: result)
        continuation = nil
    }

    private func schedule(after interval: DispatchTimeInterval, _ action: @escaping () -> Void) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler(handler: action)
        timer.schedule(deadline: .now() + interval)
        self.timer = timer
        timer.activate()
    }

    /// Call once, after the child has exited. Like `Process.terminationStatus`, returns the signal
    /// number for a child killed by a signal.
    private func reap() -> Int32? {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { return nil }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : signal
    }
}

/// Close-on-exec pipe with a non-blocking read end. Descriptors are kept above stderr so they
/// cannot collide with the child's standard descriptors.
private struct PipeEnds {
    let read: Int32
    let write: Int32

    init() throws {
        var raw: [Int32] = [-1, -1]
        guard pipe(&raw) == 0 else { throw Self.lastError() }
        defer { raw.forEach { close($0) } }

        let read = fcntl(raw[0], F_DUPFD_CLOEXEC, 3)
        guard read >= 0 else { throw Self.lastError() }
        let write = fcntl(raw[1], F_DUPFD_CLOEXEC, 3)
        guard write >= 0, fcntl(read, F_SETFL, O_NONBLOCK) == 0 else {
            let error = Self.lastError()
            close(read)
            if write >= 0 { close(write) }
            throw error
        }
        self.read = read
        self.write = write
    }

    func closeAll() {
        close(read)
        close(write)
    }

    private static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private extension Duration {
    /// Clamped to 0...1 year, so extreme values cannot overflow.
    var dispatchInterval: DispatchTimeInterval {
        let clamped = min(max(self, .zero), .seconds(365 * 24 * 60 * 60))
        let (seconds, attoseconds) = clamped.components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
