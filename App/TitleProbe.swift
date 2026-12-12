import ApplicationServices
import Foundation
import MDACore

/// Only this actor touches remote AX objects. Keep a live element, never a cached
/// conversation string: Lark can switch chats without changing its native title.
actor TitleProbe {
    private static let lark = ["com.larksuite.larkApp", "com.bytedance.macos.feishu"]
    private var enabled = Set<pid_t>()
    private var cache: (name: AXUIElement?, tab: AXUIElement?, at: TimeInterval)?
    private var identity: (pid_t, UInt32)?
    private var backoff = ProbeBackoff()
    private var deadline: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var available: Bool { !Task.isCancelled && now < deadline && !PointerActivity.active }

    func resolve(pid: pid_t, window: WindowSnapshot.Window?, bundle: String?, appName: String?, electron: Bool) -> String? {
        let raw = window?.title
        let lark = Self.lark.contains(bundle ?? "")
        if !lark, let raw, raw != appName { return raw }
        deadline = now + 0.15
        guard available, AXIsProcessTrusted() else { return raw }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        if lark {
            let key = (pid, window?.id ?? 0)
            if identity?.0 != key.0 || identity?.1 != key.1 {
                identity = key
                cache = nil
                backoff = ProbeBackoff()
            }
            if let title = chat(app, pid: pid) { return title }
            if raw != nil { return raw }
        }
        guard let w = focused(app) else { return raw }
        let title = (attr(w, kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? raw
        guard electron, title == nil || title == appName, available else { return title }
        if let web = webTitle(w) { return web }
        enableIfNeeded(app, pid: pid)
        return title
    }

    /// Only ask for a Chromium tree if the ordinary read didn't expose one.
    private func enableIfNeeded(_ app: AXUIElement, pid: pid_t) {
        guard available, !enabled.contains(pid) else { return }
        enabled.insert(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private func attr(_ e: AXUIElement, _ key: String) -> AnyObject? {
        guard available else { return nil }
        AXUIElementSetMessagingTimeout(e, 0.04)
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(e, key as CFString, &value) == .success ? value : nil
    }

    private func focused(_ app: AXUIElement) -> AXUIElement? {
        guard let w = attr(app, kAXFocusedWindowAttribute) else { return nil }
        return (w as! AXUIElement)
    }

    private func webTitle(_ root: AXUIElement) -> String? {
        var level = [root], visited = 0
        for _ in 0..<10 {
            var next = [AXUIElement]()
            for e in level {
                guard visited < 300, available else { return nil }
                visited += 1
                if attr(e, kAXRoleAttribute) as? String == "AXWebArea",
                   let t = attr(e, kAXTitleAttribute) as? String, !t.isEmpty { return t }
                next += attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            if next.isEmpty { break }
            level = next
        }
        return nil
    }

    private func chat(_ app: AXUIElement, pid: pid_t) -> String? {
        var previous: String?
        if let c = cache {
            let selected = c.tab.map { attr($0, kAXSelectedAttribute) as? Bool == true } ?? true
            if selected {
                let tab = c.tab.flatMap(text)
                previous = label(tab: tab, name: c.name)
                if previous != nil && now - c.at < 30 && (c.tab == nil || tab != nil) { return previous }
            }
        }
        guard available, backoff.ready(at: now) else { return previous }
        guard let root = focused(app) ?? (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first else {
            if available {
                enableIfNeeded(app, pid: pid)
                backoff.record(success: false, at: now)
            }
            return previous
        }
        let found = walk(root)
        guard !Task.isCancelled, !PointerActivity.active else { return previous }
        let title = label(tab: found.tab.flatMap(text), name: found.name)
        backoff.record(success: title != nil, at: now)
        if title != nil {
            cache = (found.name, found.tab, now)
        } else if found.name == nil && found.tab == nil {
            enableIfNeeded(app, pid: pid)
        }
        return title ?? previous
    }

    private func label(tab: String?, name: AXUIElement?) -> String? {
        if let tab, tab != "消息" && tab != "Messenger" { return tab }
        return name.flatMap(text).map { "会话：" + $0 }
    }

    /// Title / value of the element or of its first text descendant (two levels).
    private func text(_ e: AXUIElement) -> String? {
        func own(_ e: AXUIElement) -> String? {
            for k in [kAXTitleAttribute, kAXValueAttribute] { if let s = attr(e, k) as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty { return s } }
            return nil
        }
        guard attr(e, kAXRoleAttribute) != nil else { return nil }   // element is gone
        if let s = own(e) { return s }
        for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let s = own(c) { return s }
            for g in attr(c, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let s = own(g) { return s } }
        }
        return nil
    }

    /// One cross-process call per node, rather than separate requests for class,
    /// subrole and children. Missing attributes are AX error values.
    private func walk(_ root: AXUIElement) -> (name: AXUIElement?, tab: AXUIElement?) {
        var name: AXUIElement?, tab: AXUIElement?
        var stack = [root], visited = 0
        let keys = ["AXDOMClassList", kAXSubroleAttribute, kAXChildrenAttribute] as CFArray
        while let e = stack.popLast(), visited < 4000, name == nil || tab == nil {
            guard !Task.isCancelled, now < deadline - 0.015 else { break }
            if visited.isMultiple(of: 8), PointerActivity.active { break }
            visited += 1
            AXUIElementSetMessagingTimeout(e, 0.04)
            var result: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, keys, [], &result) == .success,
                  let values = result as? [Any], values.count == 3 else { continue }
            if name == nil, (values[0] as? [String])?.contains("chatWindow_chatName") == true { name = e; continue }
            if tab == nil, values[1] as? String == "AXTabButton", attr(e, kAXSelectedAttribute) as? Bool == true {
                tab = e
                if let t = text(e), t != "消息", t != "Messenger" { break }
                continue
            }
            stack += (values[2] as? [AXUIElement] ?? []).reversed()
        }
        return (name, tab)
    }
}
