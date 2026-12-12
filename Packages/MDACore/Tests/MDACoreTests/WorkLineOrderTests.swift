import Foundation
import Testing
import MDACore

struct WorkLineOrderTests {
    @Test func slotReuseAndReactivationAppend() {
        var lines = WorkLineOrder()
        lines.reconcile(["a","b","c"])
        lines.reconcile(["a","c"])
        lines.reconcile(["a","d","c"])
        #expect(lines.displayed == ["a","c","d"])
        lines.reconcile(["a","b","c","d"])
        #expect(lines.displayed == ["a","c","d","b"])
    }

    @Test func pinsAndDragSurviveReload() throws {
        var lines = WorkLineOrder()
        lines.reconcile(["a","b","c","d"])
        lines.togglePin("d")
        lines.togglePin("b")
        lines.move("d", to: "b")
        lines.move("c", to: "a")
        lines = try JSONDecoder().decode(WorkLineOrder.self, from: JSONEncoder().encode(lines))
        lines.reconcile(["a","b","c","d"])
        #expect(lines.displayed == ["b","d","c","a"])
        lines.move("a", to: "d")
        #expect(lines.pinned == ["b","a","d"])
        lines.move("b", to: "c")
        #expect(lines.displayed == ["a","d","c","b"])
        lines.togglePin("a")
        #expect(lines.pinned == ["d"])
    }

    @Test func archiveUndoPreservesOtherEdits() {
        var lines = WorkLineOrder()
        lines.reconcile(["a","b","c"])
        lines.togglePin("c")
        let previous = lines
        lines.reconcile(["a","b"])
        lines.togglePin("b")
        lines.restore("c", from: previous)
        lines.move("x", to: "b")
        #expect(lines.displayed == ["c","b","a"])
        lines.reconcile(["a","b"])
        lines.reconcile(["c","a","b"])
        #expect(lines.displayed == ["b","a","c"])
    }
}
