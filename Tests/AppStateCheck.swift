// From repo root after a Debug build with -derivedDataPath build/DerivedData:
// B=build/DerivedData/Build/Products/Debug
// swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -I "$B" -I build/DerivedData/SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite "$B/MDACore.o" "$B/GRDB.o" -lsqlite3 App/AppStartup.swift App/RefreshCoordinator.swift App/TimelineBrowser.swift Tests/AppStateCheck.swift -o build/state-check && build/state-check
import Foundation
import MDACore

@main
struct AppStateCheck {
    @MainActor static func main() async throws {
        let coordinator = RefreshCoordinator()
        var reads: [Int] = []
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            await coordinator.request {
                reads.append(1)
                await withCheckedContinuation { release = $0 }
            }
            precondition(reads == [1, 3])
        }
        while release == nil { await Task.yield() }
        // Start both requests on the main actor before resuming the suspended read.
        let second = Task.immediate { @MainActor in await coordinator.request { reads.append(2) } }
        let third = Task.immediate { @MainActor in await coordinator.request { reads.append(3) } }
        precondition(reads == [1])
        release?.resume()
        await first.value
        await second.value
        await third.value
        await coordinator.request { reads.append(4) }
        precondition(reads == [1, 3, 4])

        let store = try AppDatabase.inMemory()
        let now = Date(timeIntervalSince1970: 1_796_788_800)
        let demo = try await AppStartup.makeCore(
            demo: true, arguments: ["--demo-deepseek", "--demo-quota"], now: now,
            primary: CodexCLIBackend(), secondary: DeepSeekBackend(apiKey: { nil }))
        precondition(demo.gate.choice == .deepseek)
        let seeded = try await demo.db.todaySnapshot(now: now)
        precondition(!seeded.active.isEmpty)
        let job = await demo.queue.currentJobID
        precondition(job == nil)
        try DemoFragmentedDay.seed(store, now: now)
        let today = try await store.todaySnapshot(now: now)
        let browser = TimelineBrowser()
        await browser.refresh(db: store, now: now, today: today)
        await browser.shift(1, db: store, now: now, today: today)
        precondition(browser.viewOffset == 1 && browser.viewSnapshot != nil)
        precondition(browser.timelineScroll.kind == .top)
        await browser.shift(1, db: store, now: now, today: today)
        precondition(browser.viewOffset == 1)
        browser.goToday()
        precondition(browser.viewOffset == 0 && browser.viewSnapshot == nil)
        precondition(browser.timelineScroll.kind == .now && browser.timelineScroll.token == 2)
        print("Refresh coalescing and timeline selection passed")
    }
}
