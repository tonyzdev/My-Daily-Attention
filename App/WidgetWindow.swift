import AppKit
import MDACore
import SwiftUI

// MARK: AppKit bridges

struct GlassBackground: NSViewRepresentable {
    var tint: NSColor
    var opacity: Double
    var blur: Bool
    /// container → [frosted effect view (hidden when blur is off), tint layer at `opacity`]
    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        let fx = NSVisualEffectView()
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.autoresizingMask = [.width, .height]
        let t = NSView()
        t.wantsLayer = true
        t.autoresizingMask = [.width, .height]
        box.addSubview(fx); box.addSubview(t)
        updateNSView(box, context: context)
        return box
    }
    func updateNSView(_ box: NSView, context: Context) {
        if let fx = box.subviews.first as? NSVisualEffectView {
            let light = context.environment.colorScheme == .light
            fx.material = light ? .underWindowBackground : .hudWindow
            fx.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            fx.isHidden = !blur
        }
        box.subviews.last?.layer?.backgroundColor = tint.withAlphaComponent(opacity).cgColor
    }
}

extension View {
    /// Press and drag on anything that isn't a control (text, numbers, tiles, cards, the timeline) moves the
    /// window. Controls inside (buttons, menus, fields, draggable rows) keep their own gestures: a child's
    /// gesture wins over this one. WindowDragArea behind still covers the empty gaps.
    func movesWindow() -> some View {
        modifier(MovesWindow())
    }
}

/// Moves the window by the pointer's travel in screen coordinates (WindowDragGesture doesn't move this
/// borderless non-activating panel).
struct MovesWindow: ViewModifier {
    @State private var start: (window: NSWindow, origin: NSPoint, mouse: NSPoint)?
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { _ in
                    let m = NSEvent.mouseLocation
                    if start == nil, let w = NSApp.currentEvent?.window ?? NSApp.windows.first(where: { $0 is WidgetPanel }) {
                        start = (w, w.frame.origin, m)
                    }
                    guard let s = start else { return }
                    s.window.setFrameOrigin(NSPoint(x: s.origin.x + m.x - s.mouse.x, y: s.origin.y + m.y - s.mouse.y))
                }
                .onEnded { _ in start = nil })
    }
}

/// Drag the borderless panel from non-interactive areas.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Bottom-right resize handle (keeps top-left corner fixed).
struct ResizeGrip: NSViewRepresentable {
    final class GripView: NSView {
        private var startFrame = NSRect.zero
        private var startMouse = NSPoint.zero
        override func mouseDown(with event: NSEvent) {
            startFrame = window?.frame ?? .zero
            startMouse = NSEvent.mouseLocation
        }
        override func mouseDragged(with event: NSEvent) {
            guard let w = window else { return }
            let p = NSEvent.mouseLocation
            let dw = p.x - startMouse.x, dh = startMouse.y - p.y
            let width = max(w.minSize.width, startFrame.width + dw)
            let height = max(w.minSize.height, startFrame.height + dh)
            w.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - height, width: width, height: height), display: true)
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(Theme.ink).withAlphaComponent(0.18).setStroke()
            for i in 1...2 {
                let p = NSBezierPath()
                let o = CGFloat(i) * 4
                p.move(to: NSPoint(x: bounds.maxX - o - 2, y: 2)); p.line(to: NSPoint(x: bounds.maxX - 2, y: o + 2))
                p.stroke()
            }
        }
    }
    func makeNSView(context: Context) -> NSView { GripView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension View {
    /// Calls `action` when the mouse goes down in this window outside this view (the click still goes through).
    func onClickOutside(_ action: @escaping () -> Void) -> some View { modifier(ClickOutside(action: action)) }
}

private struct ClickOutside: ViewModifier {
    let action: () -> Void
    @State private var frame: CGRect = .zero
    @State private var monitor: Any?
    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                Color.clear.onAppear { frame = g.frame(in: .global) }.onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { e in
                    guard let w = e.window, let cv = w.contentView else { return e }
                    // SwiftUI's global space is the content view, top-left origin; the event's is bottom-left.
                    let p = CGPoint(x: e.locationInWindow.x, y: cv.bounds.height - e.locationInWindow.y)
                    if !frame.contains(p) { DispatchQueue.main.async { action() } }
                    return e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}
