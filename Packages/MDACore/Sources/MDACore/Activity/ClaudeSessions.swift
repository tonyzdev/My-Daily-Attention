import Foundation

/// Which folder a Claude Code (desktop) session works in. The window only shows the session title
/// ("Wiki最新进展概览 - Claude Code"); the desktop app keeps one JSON per session with `title` and
/// `originCwd` (the folder the user picked — for worktree sessions the repo, not `.claude/worktrees/x`).
/// Only the folder *name* is used (no full path: it would carry the user's home directory into prompts).
public final class ClaudeSessionIndex: @unchecked Sendable {
    public static let titleSuffix = " - Claude Code"

    /// `~/Library/Application Support/Claude*/claude-code-sessions` (the folder name differs by build).
    public static func defaultRoots() -> [URL] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dirs = (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { $0.lastPathComponent.hasPrefix("Claude") }
            .map { $0.appendingPathComponent("claude-code-sessions") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    struct Entry { var workspace: String; var lastActivity: Double }
    private let roots: [URL]
    private let lock = NSLock()
    private var byTitle: [String: Entry] = [:]
    private var loadedAt = Date.distantPast
    private let maxAge: TimeInterval

    public init(roots: [URL] = ClaudeSessionIndex.defaultRoots(), maxAge: TimeInterval = 30) {
        self.roots = roots; self.maxAge = maxAge
    }

    /// Session title from a window title, or nil if it isn't a Claude Code session window.
    public static func sessionTitle(fromWindowTitle t: String?) -> String? {
        guard let t, t.hasSuffix(titleSuffix) else { return nil }
        let s = String(t.dropLast(titleSuffix.count)).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    /// Folder name of the session shown in this window title. A rename or a new session is picked up on
    /// the next miss (or after `maxAge`).
    public func workspace(forWindowTitle t: String?, now: Date = Date()) -> String? {
        guard let title = Self.sessionTitle(fromWindowTitle: t) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if now.timeIntervalSince(loadedAt) > maxAge || (byTitle[title] == nil && now.timeIntervalSince(loadedAt) > 3) {
            byTitle = Self.load(roots); loadedAt = now
        }
        return byTitle[title]?.workspace
    }

    static func load(_ roots: [URL]) -> [String: Entry] {
        var out: [String: Entry] = [:]
        let fm = FileManager.default
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("local_") {
                guard let data = try? Data(contentsOf: url),
                      let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let title = (d["title"] as? String)?.trimmingCharacters(in: .whitespaces), !title.isEmpty,
                      let ws = Self.workspace(of: d) else { continue }
                let last = (d["lastActivityAt"] as? Double) ?? (d["createdAt"] as? Double) ?? 0
                // Same title in two folders: the window most likely shows the one used most recently.
                if let have = out[title], have.lastActivity >= last { continue }
                out[title] = Entry(workspace: ws, lastActivity: last)
            }
        }
        return out
    }

    /// The project folder's name. Worktree sessions record the worktree itself in `cwd` / `originCwd`
    /// (".../a-share-quant/.claude/worktrees/vigilant-goldstine-97af0a"); the project is
    /// `folderPlace.origin.cwd`, or the part of the path before "/.claude/worktrees/".
    static func workspace(of d: [String: Any]) -> String? {
        let origin = ((d["folderPlace"] as? [String: Any])?["origin"] as? [String: Any])?["cwd"] as? String
        guard let raw = [origin, d["originCwd"] as? String, d["cwd"] as? String].compactMap({ $0 }).first(where: { !$0.isEmpty })
        else { return nil }
        return projectName(ofPath: raw)
    }

    static func projectName(ofPath raw: String) -> String? {
        var path = raw
        if let r = path.range(of: "/.claude/worktrees/") { path = String(path[..<r.lowerBound]) }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }
}
