import Foundation

/// Runs `codex exec` from ChatGPT.app's bundled CLI, isolated from the user's Codex App:
/// - `--ephemeral`: no session files, so nothing shows up in Codex App history
/// - `--ignore-user-config` (+ `--ignore-rules`): don't inherit full-access sandbox, notify hooks,
///   MCP servers, service tier, exec rules from ~/.codex; model/effort/search passed explicitly
/// - `-s read-only`, cwd = the App's own temp dir
/// - auth.json is shared in place (never copied: copying refresh tokens invalidates them)
public struct CodexCLIBackend: LLMBackend {
    public static let defaultExecutable = URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")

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

    /// Local checks only. A version identifies the CLI, not its capabilities or quota.
    /// Do not send a prompt, consume quota, or display raw authentication output.
    public func health() async -> Health {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return Health(ok: false, version: nil, message: "找不到 codex CLI：\(executable.path)")
        }
        do {
            func check(_ args: [String]) async throws -> ProcessRunner.Result {
                try await ProcessRunner.run(executable, args, stdin: nil, cwd: workRoot, timeout: 5)
            }
            let version = try await check(["--version"])
            let v = version.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard version.status == 0, v.hasPrefix("codex-cli "), v.split(separator: " ").count >= 2 else {
                return Health(ok: false, version: nil, message: "无法识别 Codex CLI 版本")
            }
            let help = try await check(["exec", "--ephemeral", "--ignore-user-config", "--ignore-rules",
                                        "--skip-git-repo-check", "-s", "read-only", "--help"])
            guard help.status == 0, help.stdout.contains("--output-schema") else {
                return Health(ok: false, version: v, message: "Codex CLI 不支持所需的执行参数")
            }
            let login = try await check(["login", "status"])
            guard login.status == 0 else {
                return Health(ok: false, version: v, message: "请检查 Codex CLI 登录状态")
            }
            return Health(ok: true, version: v, message: v)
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
        guard r.status == 0 else {
            if let reset = Self.quotaReset(in: r.stderr + "\n" + r.stdout) { throw LLMError.quotaExhausted(backend: name, resetAt: reset) }
            throw LLMError.processFailed(code: r.status, stderr: tail)
        }
        guard let data = try? Data(contentsOf: out), !data.isEmpty else { throw LLMError.emptyOutput }
        return LLMResponse(rawOutput: String(decoding: data, as: UTF8.self), stderrTail: tail, backendName: name)
    }
}

extension CodexCLIBackend {
    /// "You've hit your usage limit. Visit … or try again at Dec 12th, 2026 4:52 PM." → that time (local
    /// time, as the CLI prints it). An hour from now when the limit message is there but the time doesn't
    /// parse; nil when it isn't a usage-limit failure.
    public static func quotaReset(in text: String, now: Date = Date(), timeZone: TimeZone = .current) -> Date? {
        let lower = text.lowercased()
        guard lower.contains("usage limit") || lower.contains("rate limit reached") || lower.contains("quota exceeded") else { return nil }
        let fallback = now.addingTimeInterval(3600)
        guard let r = text.range(of: "try again at ", options: .caseInsensitive) else { return fallback }
        var s = String(text[r.upperBound...].prefix { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
        while let last = s.last, ".!".contains(last) { s.removeLast() }
        // Drop ordinal suffixes: "12th," → "12,", "1st" → "1".
        s = s.replacingOccurrences(of: #"(\d+)(st|nd|rd|th)\b"#, with: "$1", options: .regularExpression)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone
        for fmt in ["MMM d, yyyy h:mm a", "MMMM d, yyyy h:mm a", "MMM d, yyyy H:mm", "yyyy-MM-dd HH:mm", "h:mm a"] {
            f.dateFormat = fmt
            guard let d = f.date(from: s) else { continue }
            if fmt == "h:mm a" {   // time only: today, or tomorrow if that has passed
                var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
                let c = cal.dateComponents([.hour, .minute], from: d)
                guard let t = cal.date(bySettingHour: c.hour ?? 0, minute: c.minute ?? 0, second: 0, of: now) else { continue }
                return t > now ? t : t.addingTimeInterval(86_400)
            }
            return d
        }
        return fallback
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
