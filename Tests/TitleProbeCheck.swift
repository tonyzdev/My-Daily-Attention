// Standalone check. Compile only with TitleProbe so these local AX stand-ins
// replace system calls without touching any running application.
// B=build/DerivedData/Build/Products/Debug
// swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -I "$B" -I build/DerivedData/SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite "$B/MDACore.o" "$B/GRDB.o" -lsqlite3 App/TitleProbe.swift Tests/TitleProbeCheck.swift -o build/probe-check && build/probe-check
import ApplicationServices
import Foundation
import MDACore

// A synthetic Lark AX tree with a replaceable chat header.
final class AXUIElement: NSObject {
    var fields: [String: Any] = [:]
}
enum Fixture {
    nonisolated(unsafe) static let app = AXUIElement()
    nonisolated(unsafe) static var count = 0
    nonisolated(unsafe) static var stopAfter = Int.max
    nonisolated(unsafe) static var writes = 0
    static func reset(_ title: String) {
        let root = AXUIElement(), tab = AXUIElement(), header = AXUIElement()
        app.fields = [kAXFocusedWindowAttribute: root]
        tab.fields = [kAXSubroleAttribute: "AXTabButton", kAXTitleAttribute: "消息", kAXSelectedAttribute: true]
        header.fields = ["AXDOMClassList":["chatWindow_chatName"], kAXTitleAttribute: title]
        root.fields = [kAXChildrenAttribute: (0..<32).map { _ in AXUIElement() } + [tab,header]]
        count = 0
    }
}
enum PointerActivity {
    nonisolated(unsafe) static var sinceRelease: Double = 1e9
    static var active: Bool { Fixture.count >= Fixture.stopAfter }
    static func interrupted(since start: Double, motion: Bool) -> Bool { active }
}
func AXIsProcessTrusted() -> Bool { true }
func AXUIElementCreateApplication(_ pid: pid_t) -> AXUIElement { Fixture.app }
func AXUIElementSetMessagingTimeout(_ e: AXUIElement,_ timeout: Float) {}
func AXUIElementIsAttributeSettable(_ e: AXUIElement,_ k: CFString,_ b: inout DarwinBoolean) -> AXError { .attributeUnsupported }
func AXUIElementSetAttributeValue(_ e: AXUIElement,_ k: CFString,_ v: CFBoolean) -> AXError {
    Fixture.writes += 1
    return .failure
}
func AXUIElementCopyAttributeValue(_ e: AXUIElement,_ k: CFString,_ v: inout AnyObject?) -> AXError {
    v = e.fields[k as String] as AnyObject?
    return v == nil ? .noValue : .success
}
func AXUIElementCopyMultipleAttributeValues(_ e: AXUIElement,_ keys: CFArray,_ opts: AXCopyMultipleAttributeOptions,_ result: inout CFArray?) -> AXError {
    Fixture.count += 1
    result = (keys as! [String]).map { e.fields[$0] ?? NSNull() } as CFArray
    return .success
}
@main struct TitleProbeCheck {
    static func main() async {
        let lark = "com.larksuite.larkApp"
        let window = WindowSnapshot.Window(pid: 44, id: 7, frame: .zero, title: "Lark", layer: 0)
        func read(_ probe: TitleProbe) async -> String? {
            await probe.resolve(pid:44,window:window,bundle:lark,appName:"Lark",electron:false,since:ProcessInfo.processInfo.systemUptime)
        }
        let codex = WindowSnapshot.Window(pid: 45, id: 8, frame: .zero, title: "Project A – Session B", layer: 0)
        precondition(!TitleProbe.needsProbe(window: codex, bundle: "com.openai.codex", appName: "ChatGPT"))
        precondition(TitleProbe.needsProbe(window: nil, bundle: "com.openai.codex", appName: "ChatGPT"))
        precondition(TitleProbe.needsProbe(window: window, bundle: lark, appName: "Lark"))
        // Start a drag just after each possible request in a long tree walk.
        for n in 1...32 {
            Fixture.reset("A")
            Fixture.stopAfter = n
            let probe = TitleProbe()
            let interrupted = await read(probe)
            precondition(Fixture.count == n && interrupted != "会话：A")
            Fixture.stopAfter = .max
            Fixture.reset("B")
            let resumed = await read(probe)
            precondition(resumed == "会话：B")
        }
        // A detached element may still return its old value. A click should
        // force a new walk even though the native window ID has not changed.
        let probe = TitleProbe()
        Fixture.reset("First")
        let first = await read(probe)
        precondition(first == "会话：First")
        Fixture.reset("Second")
        PointerActivity.sinceRelease = 0
        let second = await read(probe)
        precondition(second == "会话：Second")
        Fixture.app.fields = [:]
        _ = await read(TitleProbe())
        precondition(Fixture.writes == 0)
        print("Passed 32 drag interruptions, chat recovery, cache invalidation and native title routing")
    }
}
