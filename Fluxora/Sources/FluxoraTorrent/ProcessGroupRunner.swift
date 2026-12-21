import Darwin
import Foundation

// Phase 22 (M9): subprocess runner that puts the child in
// its own process group, so cancelling signals the whole
// tree (aria2c and any helper it spawns), not just the direct child.
// Foundation `Process` cannot setpgid, so this uses
// posix_spawn with POSIX_SPAWN_SETPGROUP directly.
//
// Termination contract:
// - `terminate()` sends SIGTERM to the child's process
//   group (kill(-pid)), falling back to the child alone.
// - If the child is still alive 4 s later, SIGKILL goes to
//   the group (then the child) the same way.
// - `terminate()` before `launch()` is remembered and
//   applied immediately after spawn.
// - After the child exits, output pipes are drained for at
//   most ~0.5 s before `onExit` fires, so a grandchild that
//   inherited stdout/stderr cannot wedge completion. Reader
//   threads poll with a stop flag and close their fd; data
//   arriving after the drain window is dropped.
//
// `@unchecked Sendable` justification: all mutable state is
// under `lock`; output/exit closures are `@Sendable` and are
// invoked outside the lock. Reader/wait threads are
// dedicated Foundation threads (no cooperative/GCD thread
// blocks on waitpid or pipe reads; only the 4 s SIGKILL
// escalation timer uses a GCD delay).
//
// This file is duplicated in FluxoraMedia (the engines
// are independent targets with no shared dependency).
final class ProcessGroupRunner: @unchecked Sendable {
    struct LaunchError: Error, LocalizedError {
        let code: Int32
        var errorDescription: String? {
            String(cString: strerror(code))
        }
    }

    /// Grace period between SIGTERM and SIGKILL.
    static let killGraceSeconds: TimeInterval = 4
    /// Bounded post-exit pipe drain.
    static let drainSeconds: TimeInterval = 0.5

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]
    private let currentDirectory: URL?
    private let onStdout: @Sendable (Data) -> Void
    private let onStderr: @Sendable (Data) -> Void

    private let lock = NSLock()
    private var pid: pid_t = 0
    private var launched = false
    private var exited = false
    private var terminateRequested = false
    private var stopReading = false
    private var readersFinished = 0
    private var onExit: (@Sendable (Int32) -> Void)?

    init(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        currentDirectory: URL? = nil,
        onStdout: @escaping @Sendable (Data) -> Void,
        onStderr: @escaping @Sendable (Data) -> Void
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.onStdout = onStdout
        self.onStderr = onStderr
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return launched && !exited
    }

    /// Exit handler, set before `launch()`. Receives the
    /// exit code, or the signal number when the child was
    /// killed by a signal (matching
    /// `Process.terminationStatus` semantics callers used).
    func setOnExit(
        _ handler: @escaping @Sendable (Int32) -> Void
    ) {
        lock.lock()
        onExit = handler
        lock.unlock()
    }

    /// Pure wait-status decoding (unit-tested): WIFEXITED /
    /// WIFSIGNALED are C macros Swift cannot import, so the
    /// POSIX bit layout is decoded directly.
    static func exitStatus(fromWaitStatus status: Int32)
        -> Int32
    {
        let signal = status & 0x7F
        if signal == 0 {
            return (status >> 8) & 0xFF
        }
        // 0x7F means stopped, which waitpid without WUNTRACED
        // never reports; surface it as a generic failure.
        return signal == 0x7F ? 1 : signal
    }

    func launch() throws {
        // Phase 32 fail-closed: never let posix_spawn
        // resolve a bare name through PATH. Callers pass
        // a discovered absolute path; anything else is a
        // programming error, not a lookup opportunity.
        guard executable.path.hasPrefix("/") else {
            throw LaunchError(code: EINVAL)
        }
        var stdoutPipe: [Int32] = [0, 0]
        var stderrPipe: [Int32] = [0, 0]
        guard pipe(&stdoutPipe) == 0 else {
            throw LaunchError(code: errno)
        }
        guard pipe(&stderrPipe) == 0 else {
            let code = errno
            close(stdoutPipe[0])
            close(stdoutPipe[1])
            throw LaunchError(code: code)
        }
        // Read ends (and write ends pre-dup2) must not leak
        // into other children spawned concurrently; dup2
        // clears FD_CLOEXEC on the child's 1/2.
        for fd in stdoutPipe + stderrPipe {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(
            &actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0
        )
        posix_spawn_file_actions_adddup2(
            &actions, stdoutPipe[1], STDOUT_FILENO
        )
        posix_spawn_file_actions_adddup2(
            &actions, stderrPipe[1], STDERR_FILENO
        )
        for fd in stdoutPipe + stderrPipe where fd > STDERR_FILENO {
            posix_spawn_file_actions_addclose(&actions, fd)
        }
        if let currentDirectory {
            // Darwin extension (macOS 10.15+); the app
            // targets macOS 14.
            posix_spawn_file_actions_addchdir_np(
                &actions, currentDirectory.path
            )
        }

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New process group whose id is the child's pid:
        // kill(-pid) then reaches every grandchild that did
        // not itself call setpgid/setsid.
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP)
        )
        posix_spawnattr_setpgroup(&attributes, 0)

        var argv: [UnsafeMutablePointer<CChar>?] =
            ([executable.path] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = environment
            .sorted { $0.key < $1.key }
            .map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for pointer in argv + envp {
                if let pointer { free(pointer) }
            }
        }

        var childPid: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer {
            argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(
                    &childPid,
                    executable.path,
                    &actions,
                    &attributes,
                    argvBuffer.baseAddress,
                    envBuffer.baseAddress
                )
            }
        }
        close(stdoutPipe[1])
        close(stderrPipe[1])
        guard result == 0, childPid > 0 else {
            close(stdoutPipe[0])
            close(stderrPipe[0])
            throw LaunchError(code: result == 0 ? EIO : result)
        }

        lock.lock()
        pid = childPid
        launched = true
        let terminateNow = terminateRequested
        lock.unlock()

        let stdoutFD = stdoutPipe[0]
        let stderrFD = stderrPipe[0]
        Thread { [self] in
            readLoop(fd: stdoutFD, handler: onStdout)
        }.start()
        Thread { [self] in
            readLoop(fd: stderrFD, handler: onStderr)
        }.start()
        Thread { [self] in
            waitLoop(childPid: childPid)
        }.start()

        if terminateNow { terminate() }
    }

    /// SIGTERM the process group; SIGKILL it after the grace
    /// period if the child has not exited. Idempotent, and
    /// safe before launch / after exit.
    func terminate() {
        lock.lock()
        if exited {
            lock.unlock()
            return
        }
        terminateRequested = true
        let childPid = pid
        let wasLaunched = launched
        lock.unlock()
        guard wasLaunched, childPid > 0 else { return }
        signalGroup(childPid, SIGTERM)
        DispatchQueue.global().asyncAfter(
            deadline: .now() + Self.killGraceSeconds
        ) { [weak self] in
            guard let self, self.isRunning else { return }
            self.signalGroup(childPid, SIGKILL)
        }
    }

    private func signalGroup(_ childPid: pid_t, _ signal: Int32) {
        // Negative pid = process group. If the group is
        // already gone (ESRCH) fall back to the child alone;
        // both failing is harmless (nothing left to signal).
        if kill(-childPid, signal) != 0 {
            _ = kill(childPid, signal)
        }
    }

    private func readLoop(
        fd: Int32,
        handler: @Sendable (Data) -> Void
    ) {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            lock.lock()
            let stopping = stopReading
            lock.unlock()
            if stopping { break }
            var descriptor = pollfd(
                fd: fd, events: Int16(POLLIN), revents: 0
            )
            let ready = poll(&descriptor, 1, 100)
            if ready > 0 {
                let events = Int32(descriptor.revents)
                if events & (POLLIN | POLLHUP) != 0 {
                    let count = read(fd, &buffer, buffer.count)
                    if count > 0 {
                        handler(Data(buffer[..<count]))
                    } else if count == 0 {
                        break // EOF: every writer closed.
                    } else if errno != EINTR {
                        break
                    }
                } else if events & (POLLERR | POLLNVAL) != 0 {
                    break
                }
            } else if ready < 0, errno != EINTR {
                break
            }
        }
        close(fd)
        lock.lock()
        readersFinished += 1
        lock.unlock()
    }

    private func waitLoop(childPid: pid_t) {
        var status: Int32 = 0
        var waited: pid_t
        repeat {
            waited = waitpid(childPid, &status, 0)
        } while waited == -1 && errno == EINTR

        lock.lock()
        exited = true
        lock.unlock()

        // Bounded drain: give reader threads a short window
        // to deliver buffered output, then stop them even if
        // a grandchild still holds a pipe open.
        let deadline = Date().addingTimeInterval(
            Self.drainSeconds
        )
        while Date() < deadline {
            lock.lock()
            let finished = readersFinished
            lock.unlock()
            if finished >= 2 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        lock.lock()
        stopReading = true
        let handler = onExit
        lock.unlock()
        handler?(Self.exitStatus(fromWaitStatus: status))
    }
}

/// Phase 22 (M11): allowlisted subprocess environment.
/// The GUI process environment is never inherited wholesale
/// (it can carry tokens, DYLD_* injection variables, and a
/// PATH pointing at user-writable directories). Children get
/// a fixed trusted PATH plus HOME (aria2's DHT table,
/// tool caches), TMPDIR, and locale variables only.
enum SubprocessEnvironment {
    static let trustedPathDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ]

    static func sanitized(
        from environment: [String: String] =
            ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var result: [String: String] = [
            "PATH": trustedPathDirectories
                .joined(separator: ":")
        ]
        for key in ["HOME", "TMPDIR", "LANG", "LC_ALL"] {
            if let value = environment[key], !value.isEmpty {
                result[key] = value
            }
        }
        if result["LANG"] == nil, result["LC_ALL"] == nil {
            result["LANG"] = "en_US.UTF-8"
        }
        return result
    }
}

/// Phase 22: capped partial-line buffer for subprocess
/// stdout. A child (or a grandchild writing to the inherited
/// pipe) that never emits a newline must not grow memory
/// without bound: once the unterminated remainder exceeds
/// `maxPartialLineBytes` it is dropped whole, and single
/// lines longer than the cap are skipped. Legitimate
/// progress/destination lines are far below 64 KiB.
struct CappedLineBuffer {
    static let maxPartialLineBytes = 65_536

    private var buffer = Data()
    private let separators: Set<UInt8>

    init(separators: Set<UInt8> = [0x0A]) {
        self.separators = separators
    }

    /// Appends a chunk and returns complete lines (without
    /// their separator), skipping over-long lines.
    mutating func append(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let index = buffer.firstIndex(
            where: { separators.contains($0) }
        ) {
            let lineData = buffer[..<index]
            buffer.removeSubrange(...index)
            guard lineData.count <= Self.maxPartialLineBytes,
                  let line = String(
                      data: Data(lineData), encoding: .utf8
                  )
            else { continue }
            lines.append(line)
        }
        if buffer.count > Self.maxPartialLineBytes {
            // Unterminated garbage: drop it rather than
            // splicing a fake line from its tail.
            buffer = Data()
        }
        return lines
    }

    /// Final unterminated line at process exit, if any and
    /// within the cap.
    mutating func flush() -> String? {
        let remaining = buffer
        buffer = Data()
        guard !remaining.isEmpty,
              remaining.count <= Self.maxPartialLineBytes
        else { return nil }
        return String(data: remaining, encoding: .utf8)
    }
}
