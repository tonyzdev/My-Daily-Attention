import Foundation
import Testing
@testable import MDACore

@Suite struct WindowSnapshotTests {
    typealias Window = WindowSnapshot.Window
    let display = CGRect(x: -1000, y: 400, width: 1000, height: 800)
    func window(_ pid: Int32 = 1, id: UInt32 = 7, title: String = "Lark", layer: Int = 0,
                frame: CGRect = CGRect(x: -1100, y: 600, width: 600, height: 800)) -> Window {
        Window(pid: pid, id: id, frame: frame, title: title, layer: layer)
    }

    @Test func cropClipsToDisplayAndSkipsPanels() {
        let shot = WindowSnapshot([window(id: 2, layer: 3), window(), window(id: 9)])
        #expect(shot.front(1)?.id == 7)
        #expect(shot.crop(pid: 1, on: display) == CGRect(x: 0, y: 0.25, width: 0.5, height: 0.75))
        #expect(shot.crop(pid: 2, on: display) == nil)
        #expect(shot.crop(pid: 1, on: .zero) == nil)
    }

    @Test func floatingSensitiveAppsRemainVisibleOnlyOnTheirDisplay() {
        let shot = WindowSnapshot([window(), window(2, layer: 3), window(3, layer: -1),
                                   window(4, frame: CGRect(x: 0, y: 0, width: 700, height: 700))])
        #expect(shot.visiblePIDs(on: display) == [1, 2])
    }

    @Test func noCrossWindowOrStaleChatReuse() {
        let reading = WindowSnapshot.Reading(window: window(), title: "会话：A", at: 10)
        func title(_ w: Window, _ now: Double = 11) -> String? {
            reading.resolvedTitle(for: w, now: now, maxAge: 2.5)
        }
        #expect(title(window()) == "会话：A")
        #expect(title(window(2)) == "Lark")
        #expect(title(window(id: 8)) == "Lark")
        #expect(title(window(title: "Meeting")) == "Meeting")
        #expect(title(window(), 13) == "Lark")
        #expect(title(window(), 9) == "Lark")
    }

    @Test func missingTreeRetriesThenRecovers() {
        var b = ProbeBackoff()
        var t = 0.0
        for delay in [4.0, 8, 16, 30, 30] {
            #expect(b.ready(at: t))
            b.record(success: false, at: t)
            t += delay
            #expect(!b.ready(at: t - 0.1))
        }
        b.record(success: true, at: t)
        #expect(b.ready(at: t))
        b.record(success: false, at: t)
        #expect(b.ready(at: t + 4))
    }

    @Test func busyInputCoalescesButPreservesLongAppSwitches() {
        var gate = InteractionGate()
        #expect(gate.action(active: true, now: 10) == .wait)
        #expect(gate.action(active: true, now: 11.9) == .wait)
        #expect(gate.action(active: true, now: 12) == .appOnly)
        #expect(gate.action(active: true, now: 12.35) == .wait)
        #expect(gate.action(active: false, now: 13) == .full)
        #expect(gate.action(active: true, now: 30) == .wait)
    }
}
