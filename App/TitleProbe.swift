import ApplicationServices
import Foundation
import MDACore

/// Only this actor touches remote AX objects. Keep a live element, never a cached
/// conversation string: Lark can switch chats without changing its native title.
actor TitleProbe {
    private var checkedAccessibility = Set<pid_t>()
    private var cache: (name: AXUIElement?, tab: AXUIElement, at: TimeInterval)?
    private var identity: (pid_t, UInt32)?
    private var backoff = ProbeBackoff()
    private var lastSearch: TimeInterval = 0
    private var started: TimeInterval = 0
    private var deadline: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var available: Bool {
        !Task.isCancelled && now < deadline && !PointerActivity.interrupted(since: started, motion: true)
    }

    static func isLark(_ bundle: String?) -> Bool { LarkNavigation.isLark(bundle) }

    static func needsProbe(window: WindowSnapshot.Window?, bundle: String?, appName: String?) -> Bool {
        isLark(bundle) || window?.title == nil || window?.title == appName
    }

    func resolve(pid: pid_t, window: WindowSnapshot.Window?, bundle: String?, appName: String?, electron: Bool, since start: TimeInterval) -> String? {
        let raw = window?.title
        started = start
        deadline = now + 0.15
        guard available, AXIsProcessTrusted() else { return raw }
        let app: AXUIElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        if Self.isLark(bundle) {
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
        guard available, !checkedAccessibility.contains(pid) else { return }
        let key = "AXManualAccessibility" as CFString
        var writable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(app, key, &writable)
        guard available else { return }
        if status == .attributeUnsupported || (status == .success && !writable.boolValue) {
            checkedAccessibility.insert(pid)
            return
        }
        guard status == .success else { return }
        if attr(app, key as String) as? Bool == true {
            checkedAccessibility.insert(pid)
        } else if available, AXUIElementSetAttributeValue(app, key, kCFBooleanTrue) == .success {
            checkedAccessibility.insert(pid)
        }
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
        let lastClick = PointerActivity.sinceRelease
        if let c = cache {
            let age = now - c.at
            if LarkNavigation.canReuse(age: age, timeSinceClick: lastClick),
               let tab = selectedTab(c.tab), let live = label(tab: tab, name: c.name) {
                return live
            }
            // A previously selected tab or a detached header may still answer.
            // Re-discover the current selection rather than carrying its name over.
            cache = nil
        }
        // A user may have opened a chat since a failed search on an empty tab.
        if lastClick < now - lastSearch { backoff = ProbeBackoff() }
        guard available, backoff.ready(at: now) else { return nil }
        lastSearch = now
        guard let root = focused(app) ?? (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first else {
            if available {
                enableIfNeeded(app, pid: pid)
                backoff.record(success: false, at: now)
            }
            return nil
        }
        let found = walk(root)
        guard !Task.isCancelled, !PointerActivity.interrupted(since: started, motion: true) else { return nil }
        let title = label(tab: found.tabLabel, name: found.name)
        guard !Task.isCancelled, !PointerActivity.interrupted(since: started, motion: true) else { return nil }
        backoff.record(success: title != nil, at: now)
        if title != nil, let tab = found.tab {
            cache = (found.name, tab, now)
        } else if found.name == nil && found.tab == nil {
            enableIfNeeded(app, pid: pid)
        }
        return title ?? found.tabLabel
    }

    private func label(tab: String?, name: AXUIElement?) -> String? {
        LarkNavigation.label(tab: tab, chat: LarkNavigation.isMessenger(tab) ? name.flatMap { text($0, requireHeader: true) } : nil)
    }

    private func batch(_ e: AXUIElement, _ keys: CFArray) -> [Any]? {
        guard available else { return nil }
        AXUIElementSetMessagingTimeout(e, 0.04)
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, keys, [], &result) == .success,
              let values = result as? [Any], values.count == CFArrayGetCount(keys) else { return nil }
        return values
    }

    private func selectedTab(_ e: AXUIElement) -> String? {
        let keys = [kAXSelectedAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] as CFArray
        guard let v = batch(e, keys), v[0] as? Bool == true else { return nil }
        return LarkNavigation.tabLabel(title: v[1] as? String, value: v[2] as? String,
                                       description: v[3] as? String) ?? text(e)
    }

    /// Cached nodes can be recycled. Recheck the class before reading descendants.
    private func text(_ e: AXUIElement, depth: Int = 0, requireHeader: Bool = false) -> String? {
        var keys = [kAXTitleAttribute, kAXValueAttribute, kAXChildrenAttribute]
        if requireHeader { keys += ["AXDOMClassList", kAXDescriptionAttribute] }
        guard let v = batch(e, keys as CFArray) else { return nil }
        if requireHeader, (v[3] as? [String])?.contains("chatWindow_chatName") != true { return nil }
        for case let s as String in v.prefix(2) where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return s
        }
        if requireHeader, let description = v[4] as? String,
           !description.isEmpty, description.count <= 80, !description.contains("\n") {
            return description
        }
        if depth < 2 {
            for child in v[2] as? [AXUIElement] ?? [] {
                if let s = text(child, depth: depth + 1) { return s }
            }
        }
        return nil
    }

    /// One cross-process call per node, rather than separate requests for class,
    /// subrole and children. Missing attributes are AX error values.
    private func walk(_ root: AXUIElement) -> (name: AXUIElement?, tab: AXUIElement?, tabLabel: String?) {
        var tabLabel: String?
        var name: AXUIElement?, tab: AXUIElement?
        var stack = [root], visited = 0
        let keys = ["AXDOMClassList", kAXSubroleAttribute, kAXChildrenAttribute] as CFArray
        while let e = stack.popLast(), visited < 4000, name == nil || tab == nil {
            guard !Task.isCancelled, now < deadline - 0.015 else { break }
            visited += 1
            guard let values = batch(e, keys) else {
                guard available else { break }
                continue
            }
            let classes = values[0] as? [String] ?? []
            if name == nil, classes.contains("chatWindow_chatName") { name = e; continue }
            if tab == nil, values[1] as? String == "AXTabButton", let selected = selectedTab(e) {
                tab = e
                tabLabel = selected
                if !LarkNavigation.isMessenger(selected) { break }
                continue
            }
            let children = values[2] as? [AXUIElement] ?? []
            // Prefer navigation before page contents. Try the last web
            // view, retaining every sibling as a fallback for other Lark layouts.
            if classes.contains("BrowserUserViewImpl") || classes.contains("TabContentsView") {
                stack += children
            } else {
                stack += children.reversed()
            }
        }
        return (name, tab, tabLabel)
    }
}
