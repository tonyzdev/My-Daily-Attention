import AppKit
import MDACore
import SwiftUI

extension AppModel {
    @discardableResult private func sphereOp(_ body: (SphereStore) throws -> Void) -> Bool {
        guard let core else { return false }
        defer { Task { await refresh() } }
        do { try body(core.spheres); inboxError = nil; return true }
        catch SphereStore.Failure.invalidState(let reason) { inboxError = reason; return false }
        catch { inboxError = "操作失败：\(error)"; return false }
    }
    func setParent(_ id: String, parentID: String?) {
        sphereOp { try $0.setParent(id, parentID: parentID, now: now()) }
    }
    func confirmSphere(_ id: String, name: String?, parentID: String? = nil) {
        if sphereOp({ _ = try $0.confirm(id, name: name, parentID: parentID, now: now()) }) { checkClaims(id) }
    }
    func rejectSphere(_ id: String, forever: Bool = false) { sphereOp { try $0.reject(id, forever: forever, now: now()) } }
    func activateSphere(_ id: String, replacing: String?) { sphereOp { try $0.activate(id, replacing: replacing, now: now()) }; checkClaims(id) }
    func shelveSphere(_ id: String) { sphereOp { try $0.shelve(id, now: now()) } }
    func renameSphere(_ id: String, to name: String) { sphereOp { try $0.rename(id, to: name, now: now()) } }
    func markShelvedSeen() { sphereOp { try $0.markShelvedSeen() } }
    func completeStep(_ id: String, text: String) {
        sphereOp { try $0.completeNextStep(id, now: now()) }
        offerUndo("已完成「\(text)」", at: .step(id)) { [weak self] in self?.reopenStep(id) }
    }
    func reopenStep(_ id: String) { sphereOp { try $0.reopenNextStep(id) } }
    func completeSphere(_ id: String, name: String) {
        let slot = archiveSlot(id)
        guard sphereOp({ try $0.complete(id, now: now()) }) else { return }
        offerUndo("「\(name)」已完成并归档", at: slot) { [weak self, lineOrder] in
            self?.undoArchive(id, previous: lineOrder)
        }
    }
    func reopenSphere(_ id: String) { sphereOp { try $0.reopen(id, now: now()) }; checkClaims(id) }

    // MARK: Claiming earlier time

    /// A line just became active: look for earlier time today that may be its (a suggestion, never moved silently).
    private func checkClaims(_ id: String) {
        guard let core, !isDemo else { return }
        Task { do { try await core.checkClaims(for: id) } catch { SelfTest.log("claim check enqueue error \(error)") } }
    }
    func claim(_ s: ClaimSuggestion, lineName: String) {
        guard let core else { return }
        do {
            let secs = try LineClaims.claim(core.db, s.id, now: now())
            SelfTest.log("claimed \(Int(secs))s for \(s.sphereId)")
            offerUndo("「\(lineName)」认领了之前的 \(Fmt.minutes(secs))", at: .line(s.sphereId)) { [weak self] in self?.undoClaim(s.id) }
        } catch { inboxError = "认领失败：\(error)" }
        Task { await refresh() }
    }
    func dismissClaim(_ s: ClaimSuggestion) {
        guard let core else { return }
        do { try LineClaims.dismiss(core.db, s.id, now: now()) } catch { inboxError = "操作失败：\(error)" }
        Task { await refresh() }
    }
    private func undoClaim(_ claimID: String) { undoClaims([claimID]) }
    private func undoClaims(_ ids: [String]) {
        guard let core else { return }
        do { for id in ids { try LineClaims.undo(core.db, id, now: now()) } } catch { inboxError = "撤销失败：\(error)" }
        Task { await refresh() }
    }
    /// 撤销追溯: every claim of the line in effect (the button shows their sum).
    func undoClaim(sphereID: String, name: String) {
        guard let core, let ids = try? core.db.writer.read({ try LineClaims.activeClaims($0, sphereID: sphereID) }), !ids.isEmpty else { return }
        undoClaims(ids)
    }
    func answerCheck(_ check: SphereCheck, _ a: SphereStore.CheckAnswer) {
        let slot = archiveSlot(check.sphereId)
        guard sphereOp({ try $0.answerCheck(check.id, a, now: now()) }) else { return }
        if a == .completed {
            offerUndo("「\(check.sphereName)」已完成并归档", at: slot) { [weak self, lineOrder] in
                self?.undoArchive(check.sphereId, previous: lineOrder)
            }
        }
    }
    private func undoArchive(_ id: String, previous: WorkLineOrder) {
        sphereOp { store in
            try store.reopen(id, now: now())
            lineOrder.restore(id, from: previous)
        }
    }

    /// Where an archived line's card was: the undo takes its place in the list (after the cards if it had none).
    private func archiveSlot(_ id: String) -> UndoOffer.Place {
        let active = orderedCards(snapshot?.active ?? [])
        let i = active.firstIndex { $0.id == id }
        return .card(index: i ?? active.count, color: i.map { active[$0].colorToken } ?? "s3")
    }
}
