import Foundation

/// Runs `codex exec` from ChatGPT.app's bundled CLI, isolated from the user's Codex App:
/// - `--ephemeral`: no session files, so nothing shows up in Codex App history
/// - `--ignore-user-config` (+ `--ignore-rules`): don't inherit full-access sandbox, notify hooks,
///   MCP servers, service tier, exec rules from ~/.codex; model/effort/search passed explicitly
/// - `-s read-only`, cwd = the App's own temp dir
/// - auth.json is shared in place (never copied: copying refresh tokens invalidates them)
public struct CodexCLIBackend: LLMBackend {
    public static let defaultExecutable = URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
    public static let expectedVersionPrefix = "0.174"

    public let name = "codex-cli"
    public let executable: URL
    public let workRoot: URL

    public init(executable: URL = CodexCLIBackend.defaultExecutable, workRoot: URL = AppPaths.codexWorkDir) {
        self.executable = executable
        self.workRoot = workRoot
    }

    /// Argument vector for one call. Pure, unit-tested.
    public static func arguments(model: ModelConfig, webSearch: Bool, images: [URL],
                                 schemaPath: String, outputPath: String, workDir: String) -> [String] {
        var args: [String] = []
        // --search is a top-level codex flag (must precede the subcommand).
        if webSearch { args.append("--search") }
        args += ["exec",
                 "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                 "-s", "read-only",
                 "-m", model.model,
                 "-c", "model_reasoning_effort=\(model.reasoningEffort)",
                 "-C", workDir,
                 "--color", "never",
                 "--output-schema", schemaPath,
                 "-o", outputPath]
        for img in images { args += ["-i", img.path] }
        args.append("-")  // prompt from stdin
        return args
    }

    public struct Health: Sendable { public var ok: Bool; public var version: String?; public var message: String }

    /// Checked at launch; the widget shows `message` when not ok (never fail silently).
    public func health() async -> Health {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return Health(ok: false, version: nil, message: "找不到 codex CLI：\(executable.path)")
        }
        do {
            let r = try await ProcessRunner.run(executable, ["--version"], stdin: nil, cwd: workRoot, timeout: 20)
            let v = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = v.contains(Self.expectedVersionPrefix)
            return Health(ok: ok, version: v, message: ok ? v : "codex 版本变了：\(v)（预期 \(Self.expectedVersionPrefix)）")
        } catch {
            return Health(ok: false, version: nil, message: "codex 无法运行：\(error)")
        }
    }

    public func run(_ request: LLMRequest) async throws -> LLMResponse {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw LLMError.backendUnavailable(executable.path)
        }
        let dir = workRoot.appendingPathComponent(request.callID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let schema = dir.appendingPathComponent("schema.json")
        let out = dir.appendingPathComponent("last_message.json")
        try request.schemaJSON.write(to: schema)

        let args = Self.arguments(model: request.model, webSearch: request.webSearch, images: request.images,
                                  schemaPath: schema.path, outputPath: out.path, workDir: dir.path)
        let r = try await ProcessRunner.run(executable, args, stdin: Data(request.prompt.utf8), cwd: dir, timeout: request.timeout)
        let tail = String(r.stderr.suffix(4000))
        guard r.status == 0 else { throw LLMError.processFailed(code: r.status, stderr: tail) }
        guard let data = try? Data(contentsOf: out), !data.isEmpty else { throw LLMError.emptyOutput }
        return LLMResponse(rawOutput: String(decoding: data, as: UTF8.self), stderrTail: tail, backendName: name)
    }
}

/// Minimal async subprocess runner with timeout.
public enum ProcessRunner {
    public struct Result: Sendable { public var status: Int32; public var stdout: String; public var stderr: String }

    public static func run(_ exe: URL, _ args: [String], stdin: Data?, cwd: URL, timeout: TimeInterval) async throws -> Result {
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.currentDirectoryURL = cwd
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = inPipe

        let outBuf = LockedData(), errBuf = LockedData()
        outPipe.fileHandleForReading.readabilityHandler = { h in outBuf.append(h.availableData) }
        errPipe.fileHandleForReading.readabilityHandler = { h in errBuf.append(h.availableData) }

        return try await withCheckedThrowingContinuation { cont in
            let finished = LockedFlag()
            p.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                outBuf.append(outPipe.fileHandleForReading.readDataToEndOfFile())
                errBuf.append(errPipe.fileHandleForReading.readDataToEndOfFile())
                guard finished.set() else { return }
                cont.resume(returning: Result(status: proc.terminationStatus,
                                              stdout: outBuf.string, stderr: errBuf.string))
            }
            do { try p.run() } catch {
                if finished.set() { cont.resume(throwing: error) }
                return
            }
            if let stdin { inPipe.fileHandleForWriting.write(stdin) }
            try? inPipe.fileHandleForWriting.close()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard p.isRunning, finished.set() else { return }
                p.terminate()
                cont.resume(throwing: LLMError.timeout(timeout))
            }
        }
    }
}

final class LockedData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

final class LockedFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    /// Returns true the first time only.
    func set() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
