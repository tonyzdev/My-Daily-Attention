import AppKit
import MDACore

/// `--recompute-days [--dry-run]`: headless, then exit. Uses the DB in MDA_SUPPORT_DIR (default: the real one);
/// records nothing and starts no AI. Dry run: prints the old-calendar vs waking-period table and writes nothing.
/// Otherwise: `VACUUM INTO` backup first (no backup → stop), then append daily_stats.v2(waking) for frozen periods.
enum RecomputeCLI {
    @MainActor static func run(_ args: [String]) -> Never {
        let dry = args.contains("--dry-run")
        do {
            let db = try AppDatabase.onDisk()
            let now = Date()
            let stamp: String = {
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone
                f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: now)
            }()
            let report = try db.writer.read { try DayRecompute.compare($0, now: now) }
            let text = DayRecompute.render(report)
            print("DB: \(AppPaths.databaseURL.path)")
            print(text)
            if dry {
                let out = AppPaths.supportDir.appendingPathComponent("recompute-dryrun-\(stamp).md")
                try? text.write(to: out, atomically: true, encoding: .utf8)
                print("DRY RUN: nothing written. Table saved to \(out.path)")
                exit(0)
            }
            let backup = AppPaths.supportDir.appendingPathComponent("backups/attention-before-recompute-\(stamp).sqlite")
            let a = try DayRecompute.apply(db, now: now, backup: backup)
            print("BACKUP: \(a.backup.path)")
            print("APPLIED: froze \(a.frozen) periods, wrote daily_stats.v2 for \(a.written) periods (append-only)")
            exit(0)
        } catch {
            print("RECOMPUTE FAIL (nothing written after a failed backup): \(error)")
            exit(1)
        }
    }

    /// `--secretary-dump [--at "yyyy-MM-dd HH:mm"]`: the state block every AI step gets, read-only, then exit.
    @MainActor static func secretaryDump(_ args: [String]) -> Never {
        do {
            let db = try AppDatabase.onDisk()
            var at = Date()
            if let i = args.firstIndex(of: "--at"), i + 1 < args.count {
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "yyyy-MM-dd HH:mm"
                guard let d = f.date(from: args[i + 1]) else { print("bad --at"); exit(2) }
                at = d
            }
            let s = try db.writer.read { try SecretaryState.compute($0, now: at) }
            print(s.summary)
            print(s.promptBlock(.full))
            exit(0)
        } catch {
            print("SECRETARY FAIL: \(error)"); exit(1)
        }
    }
}
