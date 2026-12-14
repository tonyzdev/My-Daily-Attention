import AppKit
import MDACore
import SwiftUI

extension AppModel {
    func pasteFromPasteboard() async {
        let items = PasteReader.items(from: .general)
        SelfTest.log("paste items=\(items.count)")
        guard !items.isEmpty else { inboxError = "剪贴板里没有可用的文字、链接或图片"; return }
        await ingest(items, source: "paste")
    }

    func applyCorrection(_ item: TidiedItem) throws {
        guard let core, let request = item.correction else { return }
        let receipt = try core.db.writer.write { db -> RecentCorrection.Receipt? in
            try db.execute(sql: "UPDATE entry_tidies SET correction=NULL WHERE entry_id=? AND correction IS NOT NULL", arguments: [item.id])
            guard db.changesCount > 0 else { return nil }
            return try request.apply(db, now: item.at)
        }
        guard let receipt else { return }
        countUsage(.editTyped)
        inboxError = nil
        offerUndo("已修正 " + Fmt.minutes(receipt.seconds) + " · " + request.label, at: .card(index: 0, color: "s3")) { [weak self] in
            guard let self else { return }
            do {
                try core.db.writer.write { try receipt.undo($0) }
                self.countUsage(.undoTyped)
                Task { await self.refresh() }
            } catch { self.inboxError = error.localizedDescription }
        }
        Task { await refresh() }
    }

    func ingest(_ items: [InboxItem], source: String) async {
        guard let core else { return }
        do {
            let es = try await core.ingest(items, source: source, now: now())
            inboxError = nil
            SelfTest.log("ingested \(es.map { "\($0.kind.rawValue):\($0.id)" }.joined(separator: ","))")
        } catch {
            inboxError = "没存上：\(error)"
        }
        await refresh()
    }

    /// File an inbox paste to a line (nil = just clear it from the inbox).
    func fileEntry(_ id: String, to sphere: String?) {
        guard let core else { return }
        do { try InboxStore(core.db).file(id, to: sphere, now: now()) } catch { lastError = "\(error)" }
        Task { await refresh() }
    }
    /// 不做: off the to-do list (undo puts it back).
    func dropTodo(_ id: String, text: String) {
        guard let core else { return }
        do { try InboxStore(core.db).dropTodo(id, now: now()) } catch { lastError = "\(error)" }
        offerUndo("不做了「\(text)」", at: .step(id)) { [weak self] in
            guard let self, let core = self.core else { return }
            try? InboxStore(core.db).restoreTodo(id)
            Task { await self.refresh() }
        }
        Task { await refresh() }
    }
    /// Persist first so a paused backend can resume without losing the request.
    func retimeTodo(_ id: String, when: String) {
        guard let core else { return }
        let time = now()
        do {
            try InboxStore(core.db).retimeTodo(id, when: when, now: time)
        } catch { lastError = error.localizedDescription; return }
        Task {
            if !isDemo && !aiPaused {
                do { try await TodoTiming.enqueueDue(db: core.db, queue: core.queue, now: time) }
                catch { lastError = "已保存时间要求，排程暂未启动：" + error.localizedDescription }
            }
            await refresh()
        }
    }
    func cancelReminder(_ id: String) {
        guard let core else { return }
        do { try InboxStore(core.db).cancelReminder(id, now: now()) } catch { lastError = "\(error)" }
        Task { await refresh() }
    }

    /// A due reminder the widget showed: done with it.
    func acknowledgeReminder(_ id: String) {
        guard let core else { return }
        try? InboxStore(core.db).markNotified([id], at: now())
        Task { await refresh() }
    }
    /// Due reminder → again in an hour.
    func snoozeReminder(_ id: String) {
        guard let core else { return }
        try? core.db.writer.write { try $0.execute(sql: "UPDATE reminders SET due_at = ?, trigger = 'at', not_before = NULL WHERE id = ? AND notified_at IS NULL", arguments: [now().addingTimeInterval(3600).timeIntervalSince1970, id]) }
        Task { await refresh() }
    }
    func openNotificationSettings() {
        guard !isDemo else { return }
        if notifier.authorized == nil {
            Task { await notifier.requestAuthorization() }
        } else {
            PermissionPane.notifications.open()
        }
    }
}
