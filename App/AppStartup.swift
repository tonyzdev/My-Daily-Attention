import Foundation
import MDACore

/// Only the production core starts workers or opens a persistent store.
enum AppStartup {
    static func makeCore(demo: Bool, arguments: [String], now: Date,
                         primary: any LLMBackend, secondary: any LLMBackend) async throws -> AppCore {
        if demo {
            let db = try demoStore(arguments: arguments, now: now, backend: primary.name)
            return await AppCore(db: db, backend: primary, secondary: secondary, archiveRoot: nil)
        }
        let db = try AppDatabase.onDisk()
        try await db.writer.write { try WakingPeriods.installDefault($0) }
        let core = await AppCore(db: db, backend: primary, secondary: secondary, secret: { id, address in
            try? LocalCredential.connection(id, address).read()
        })
        try await core.start()
        return core
    }

    private static func demoStore(arguments args: [String], now: Date, backend: String) throws -> AppDatabase {
        let db = try AppDatabase.inMemory()
        if args.contains("--demo-hierarchy") { try DemoFragmentedDay.seedHierarchy(db, now: now) }
        else if args.contains("--demo-design") { try DemoSeed.seed(db, now: now) }
        else { try DemoFragmentedDay.seed(db, now: now) }
        if args.contains("--demo-stress") { try DemoStress.seed(db, now: now) }
        if args.contains("--demo-claim") || args.contains("--demo-claimed") {
            try DemoClaim.seed(db, now: now, claim: args.contains("--demo-claimed"))
        }
        let gate = BackendGate(SettingsStore(db))
        if args.contains("--demo-quota") {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = DayKey.timeZone
            let t = c.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 16, minute: 52))!
            try gate.pause(backend, until: t)
        }
        if args.contains("--demo-deepseek") { try gate.setChoice(.deepseek) }
        return db
    }
}
