import Foundation

struct CommandResult {
    let stdout: String
    let stderr: String
    let exitCode: Int32

    var succeeded: Bool { exitCode == 0 }

    var trimmedOutput: String {
        stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedError: String {
        stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Mutagen sometimes writes human-readable errors to stdout.
    var bestMessage: String {
        if !trimmedError.isEmpty { return trimmedError }
        if !trimmedOutput.isEmpty { return trimmedOutput }
        return "mutagen exited with code \(exitCode)"
    }
}

/// Thread-safe collector for a process's stdout/stderr pipes.
final class DataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = Data()
    private var _err = Data()

    var out: Data {
        get { lock.lock(); defer { lock.unlock() }; return _out }
        set { lock.lock(); _out = newValue; lock.unlock() }
    }

    var err: Data {
        get { lock.lock(); defer { lock.unlock() }; return _err }
        set { lock.lock(); _err = newValue; lock.unlock() }
    }

    func append(_ data: Data, isError: Bool, inspectAuthentication: Bool) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if isError {
            _err.append(data)
            return inspectAuthentication ? String(decoding: _err, as: UTF8.self) : nil
        }
        _out.append(data)
        return inspectAuthentication ? String(decoding: _out, as: UTF8.self) : nil
    }
}

/// Record the first reason for stopping, shared by the readers and watchdog.
private final class ProcessStopReason: @unchecked Sendable {
    enum Reason {
        case timeout
        case authentication(String)
    }
    private let lock = NSLock()
    private var reason: Reason?

    var value: Reason? {
        lock.lock(); defer { lock.unlock() }; return reason
    }

    func set(_ value: Reason) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard reason == nil else { return false }
        reason = value
        return true
    }
}

enum MutagenError: LocalizedError {
    case executableNotFound
    case commandFailed(command: String, message: String)
    case timedOut(command: String, seconds: Int)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "Could not find the `mutagen` executable. Install it or set the path in Settings."
        case let .commandFailed(command, message):
            return "mutagen \(command) failed: \(message)"
        case let .timedOut(command, seconds):
            return "mutagen \(command) timed out after \(seconds)s."
        case let .decoding(message):
            return "Could not parse mutagen output: \(message)"
        }
    }
}

/// Thin wrapper around the `mutagen` command-line interface.
final class MutagenClient {
    private(set) var executableURL: URL

    init(executableURL: URL) {
        self.executableURL = executableURL
    }

    // MARK: - Executable discovery

    /// Locate the `mutagen` binary, in priority order:
    ///
    /// 1. An explicit user override from Settings.
    /// 2. A copy bundled inside the app (self-contained installs).
    /// 3. Common system install locations. A GUI app launched from Finder does
    ///    not inherit the shell PATH, so these are checked directly.
    /// 4. The login shell's PATH, as a last resort.
    static func resolveExecutable(override: String?) -> URL? {
        if let override, !override.trimmingCharacters(in: .whitespaces).isEmpty {
            let path = (override as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }

        if let bundled = bundledExecutableURL {
            return bundled
        }

        let home = NSHomeDirectory()
        let candidates = [
            "/opt/homebrew/bin/mutagen",
            "/usr/local/bin/mutagen",
            "\(home)/.local/bin/mutagen",
            "\(home)/bin/mutagen",
            "/usr/bin/mutagen"
        ]

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }

        if let found = findViaLoginShell() {
            return URL(fileURLWithPath: found)
        }
        return nil
    }

    /// A `mutagen` binary embedded in the app bundle, if this is a bundled
    /// build. Checked in `Contents/Resources` (where the build script puts it)
    /// and next to the executable for convenience.
    static var bundledExecutableURL: URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("mutagen"))
        }
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("mutagen"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Whether `url` is the copy bundled inside the app, rather than a
    /// system-wide installation.
    static func isBundled(_ url: URL) -> Bool {
        guard let bundled = bundledExecutableURL else { return false }
        return url.resolvingSymlinksInPath().path == bundled.resolvingSymlinksInPath().path
    }

    private static func findViaLoginShell() -> String? {
        // Startup files may print above the answer.
        probe("/bin/zsh", ["-lc", "command -v mutagen"])?
            .components(separatedBy: "\n")
            .last { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Run a short helper command and return its stdout, or nil when it fails.
    /// These run the user's shell startup files, which may print a lot, hang, or
    /// leave a background process holding the pipe. Output is drained while the
    /// command runs and every wait has a limit, because the first Mutagen
    /// command waits for this.
    static func probe(_ path: String, _ arguments: [String], environment: [String: String]? = nil,
                      timeout: TimeInterval = 10) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }

        let collector = DataCollector()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                _ = collector.append(data, isError: false, inspectAuthentication: false)
            }
            drained.signal()
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            // Interactive shells ignore SIGTERM.
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        _ = drained.wait(timeout: .now() + 0.5)
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: collector.out, as: UTF8.self)
    }

    // MARK: - Process execution

    /// Stop interactive authentication as soon as it appears, rather than
    /// waiting for the watchdog while Mutagen retries an empty password.
    func run(_ arguments: [String], timeout: TimeInterval = 30) async throws -> CommandResult {
        let url = executableURL
        let commandLabel = arguments.prefix(2).joined(separator: " ")
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = url
            process.arguments = arguments
            process.environment = Self.childEnvironment

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = FileHandle.nullDevice

            let collector = DataCollector()
            let group = DispatchGroup()
            let stopReason = ProcessStopReason()
            let handlesAuthentication = arguments.first == "sync"
                && arguments.dropFirst().first.map { ["create", "resume", "reset"].contains($0) } == true

            @Sendable func stopProcess(_ reason: ProcessStopReason.Reason) {
                guard process.isRunning, stopReason.set(reason) else { return }
                process.terminate()
                // A stuck CLI may ignore SIGTERM. Never leave its spinner up.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }

            for (pipe, isError) in [(outPipe, false), (errPipe, true)] {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    while true {
                        let data = pipe.fileHandleForReading.availableData
                        if data.isEmpty { break }
                        if let output = collector.append(data, isError: isError, inspectAuthentication: handlesAuthentication),
                           ErrorSummary.isAuthenticationFailure(output) {
                            stopProcess(.authentication(output))
                        }
                    }
                }
            }

            let watchdog = DispatchWorkItem {
                stopProcess(.timeout)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

            process.terminationHandler = { finished in
                watchdog.cancel()
                // Descendants can inherit a pipe; they must not delay reporting
                // a failure after the CLI itself has already stopped.
                _ = group.wait(timeout: .now() + 0.5)
                switch stopReason.value {
                case .timeout:
                    continuation.resume(throwing: MutagenError.timedOut(
                        command: commandLabel, seconds: Int(timeout)))
                    return
                case let .authentication(message):
                    continuation.resume(throwing: MutagenError.commandFailed(
                        command: commandLabel, message: message.trimmingCharacters(in: .whitespacesAndNewlines)))
                    return
                case nil:
                    break
                }
                let result = CommandResult(
                    stdout: String(decoding: collector.out, as: UTF8.self),
                    stderr: String(decoding: collector.err, as: UTF8.self),
                    exitCode: finished.terminationStatus
                )
                continuation.resume(returning: result)
            }

            do {
                try process.run()
            } catch {
                watchdog.cancel()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Commands

    func listSessions() async throws -> [MutagenSession] {
        let result = try await run(["sync", "list", "-l", "--template", "{{json .}}"])
        guard result.succeeded else {
            throw MutagenError.commandFailed(command: "sync list", message: result.bestMessage)
        }
        // An empty result may be a bare newline; normalize it.
        let normalized = result.trimmedOutput.isEmpty ? "[]" : result.stdout
        do {
            return try JSONDecoder().decode([MutagenSession].self, from: Data(normalized.utf8))
        } catch {
            throw MutagenError.decoding(String(describing: error))
        }
    }

    func ensureDaemon() async throws {
        let result = try await run(["daemon", "start"])
        guard result.succeeded else {
            throw MutagenError.commandFailed(command: "daemon start", message: result.bestMessage)
        }
    }

    func pause(_ names: [String]) async throws { try await simple("pause", names) }
    func resume(_ names: [String]) async throws { try await simple("resume", names) }
    func terminate(_ names: [String]) async throws { try await simple("terminate", names) }
    func reset(_ names: [String]) async throws { try await simple("reset", names) }
    func flush(_ names: [String]) async throws {
        let result = try await run(["sync", "flush", "--skip-wait"] + names)
        guard result.succeeded else {
            throw MutagenError.commandFailed(command: "sync flush", message: result.bestMessage)
        }
    }

    /// Connecting to a server for the first time, or after a Mutagen update,
    /// also copies the agent there, which can take a while on a slow link.
    private static let connectTimeout: TimeInterval = 120

    private func simple(_ verb: String, _ names: [String]) async throws {
        let connects = verb == "resume" || verb == "reset"
        let result = try await run(["sync", verb] + names, timeout: connects ? Self.connectTimeout : 30)
        guard result.succeeded else {
            throw MutagenError.commandFailed(command: "sync \(verb)", message: result.bestMessage)
        }
    }

    func create(_ definition: SavedSession) async throws {
        let endpoints = [definition.alpha, definition.beta].map(NewSessionDraft.mutagenURL)
        // Mutagen hands an SSH destination to ssh unguarded, so one that starts
        // with a dash would become an ssh option such as -oProxyCommand.
        guard !endpoints.contains(where: { $0.hasPrefix("-") }) else {
            throw MutagenError.commandFailed(command: "sync create", message: "A folder or host can’t start with a dash.")
        }
        var arguments = ["sync", "create"] + endpoints
        arguments += ["--name", definition.name, "--mode", definition.mode]
        if definition.ignoreVCS { arguments.append("--ignore-vcs") }
        for path in definition.ignorePaths {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            arguments += ["--ignore", trimmed]
        }
        let result = try await run(arguments, timeout: Self.connectTimeout)
        guard result.succeeded else {
            throw MutagenError.commandFailed(command: "sync create", message: result.bestMessage)
        }
    }

    // MARK: - Environment

    /// Environment handed to Mutagen. Finder-launched apps have a minimal
    /// environment, so PATH, HOME and the SSH agent socket are set explicitly.
    static let childEnvironment: [String: String] = buildChildEnvironment()

    private static func buildChildEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = environment["HOME"] ?? NSHomeDirectory()
        environment["HOME"] = home

        let preferred = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existing = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        var ordered: [String] = []
        for entry in preferred + existing where !seen.contains(entry) {
            seen.insert(entry)
            ordered.append(entry)
        }
        environment["PATH"] = ordered.joined(separator: ":")

        if let socket = preferredAgentSocket(including: environment["SSH_AUTH_SOCK"]) {
            environment["SSH_AUTH_SOCK"] = socket
        }
        return environment
    }

    /// One way of learning about the user's SSH agent, and whether that agent
    /// currently holds any identities.
    struct AgentCandidate {
        var socket: String
        var hasKeys: Bool
    }

    /// The SSH agent socket to use. macOS hands GUI apps launchd's system
    /// agent — an `SSH_AUTH_SOCK` that exists but usually holds no identities —
    /// so an inherited value is not trusted on its own. The real agent (1Password,
    /// Bitwarden, …) is usually configured in a shell startup file, but not
    /// always the same one: `.zprofile` is read by login shells, `.zshrc` only
    /// by interactive ones. All sources are consulted and the first socket whose
    /// agent actually holds keys wins.
    static func preferredAgentSocket(including inherited: String? = nil) -> String? {
        var candidates: [AgentCandidate] = []
        var seen = Set<String>()
        let sockets = [
            inherited,
            shellEnvironmentVariable("SSH_AUTH_SOCK", arguments: ["-lc"]),
            shellEnvironmentVariable("SSH_AUTH_SOCK", arguments: ["-ic"]),
            launchctlGetenv("SSH_AUTH_SOCK")
        ]
        for raw in sockets.compactMap({ $0 }) {
            let socket = (raw as NSString).expandingTildeInPath
            guard !socket.isEmpty, !seen.contains(socket),
                  FileManager.default.fileExists(atPath: socket) else { continue }
            seen.insert(socket)
            candidates.append(AgentCandidate(socket: socket, hasKeys: agentHasKeys(socket)))
        }
        return chooseAgentSocket(candidates)
    }

    /// The first agent that holds keys, else the first agent that exists at all.
    static func chooseAgentSocket(_ candidates: [AgentCandidate]) -> String? {
        candidates.first(where: \.hasKeys)?.socket ?? candidates.first?.socket
    }

    /// Whether `ssh-add` can list identities from this agent (exit status 0).
    private static func agentHasKeys(_ socket: String) -> Bool {
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_AUTH_SOCK"] = socket
        return probe("/usr/bin/ssh-add", ["-l"], environment: environment) != nil
    }

    /// Read an environment variable the way the user's shell sees it. GUI apps
    /// launched outside a terminal do not inherit these. `arguments` selects
    /// which startup files apply: `-lc` reads the login files (e.g. `.zprofile`),
    /// `-ic` the interactive ones (e.g. `.zshrc`), where agent setup guides
    /// usually put `SSH_AUTH_SOCK`. Startup files may print output of their
    /// own, so the value travels back on a marked line. Returns nil on failure.
    private static func shellEnvironmentVariable(_ key: String, arguments: [String]) -> String? {
        let script = "printf '\\nsymplast-env:%s\\n' \"$\(key)\""
        guard let output = probe("/bin/zsh", arguments + [script]) else { return nil }
        // The last marked line wins: startup files may have printed above it.
        guard let line = output.components(separatedBy: "\n")
            .last(where: { $0.hasPrefix("symplast-env:") }) else { return nil }
        let value = line.dropFirst("symplast-env:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func launchctlGetenv(_ key: String) -> String? {
        let value = probe("/bin/launchctl", ["getenv", key])?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}
