// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Glass panels use the system overlay scroller so the legacy scroller's
/// persistent track does not form a second dark strip over the material.
/// SwiftUI can replace scroll views as content changes, so reconcile on layout.
final class GlassPanelHostingView<Content: View>: NSHostingView<Content> {
    override func layout() {
        super.layout()
        func update(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.scrollerStyle != .overlay {
                scroll.scrollerStyle = .overlay
            }
            view.subviews.forEach(update)
        }
        subviews.forEach(update)
    }
}

/// Both lightweight surfaces use the same native frame, border and shadow.
/// SwiftUI draws content only, avoiding a second outline on top of AppKit's rim.
class LightweightPanel: NSPanel {
    private var transitionGeneration = 0
    private(set) var isDismissing = false
    /// Override only in tests; production follows the system accessibility setting.
    var reduceMotionOverride: Bool?
    private var reduceMotion: Bool {
        reduceMotionOverride ?? (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !NSApp.isActive)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    init(size: NSSize, styleMask: NSWindow.StyleMask = [.borderless]) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: styleMask, backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        if styleMask.contains(.titled) {
            self.styleMask.insert(.fullSizeContentView)
            tabbingMode = .disallowed
            toolbarStyle = .unifiedCompact
        } else {
            titleVisibility = .hidden
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                standardWindowButton(kind)?.isHidden = true
            }
            setFrame(NSRect(origin: .zero, size: size), display: false)
        }
        isOpaque = false
        backgroundColor = styleMask.contains(.titled) ? NSColor(WbColor.surface) : .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .fullScreenAuxiliary]
    }
    required init?(coder: NSCoder) { nil }

    private var restingFrame: NSRect?
    private let travelDistance: CGFloat = 14

    /// Controllers set the resting location before presentation; keeping it
    /// separate from the animated frame also handles a quick reopen.
    func preparePosition(_ origin: NSPoint) {
        restingFrame = NSRect(origin: origin, size: frame.size)
    }

    func showAnimated() {
        transitionGeneration += 1
        let generation = transitionGeneration
        isDismissing = false
        let fresh = !isVisible || alphaValue < 0.05
        let target = restingFrame ?? frame
        restingFrame = target
        ignoresMouseEvents = false
        if !isVisible { alphaValue = reduceMotion ? 1 : 0 }
        if reduceMotion {
            setFrame(target, display: true)
            alphaValue = 1
            makeKeyAndOrderFront(nil)
            return
        }
        if fresh {
            var start = target
            start.origin.y += travelDistance
            setFrame(start, display: true)
        }
        makeKeyAndOrderFront(nil)
        guard generation == transitionGeneration else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(target, display: true)
            animator().alphaValue = 1
        }
    }

    func hideAnimated(immediately: Bool = false, completion: (() -> Void)? = nil) {
        transitionGeneration += 1
        let generation = transitionGeneration
        isDismissing = true
        ignoresMouseEvents = true
        let finish = { [self] in
            guard generation == transitionGeneration, isDismissing else { return }
            // Leave the final frame transparent until the next presentation;
            // resetting it while ordering out can produce a visible flash.
            alphaValue = 0
            orderOut(nil)
            isDismissing = false
            completion?()
        }
        guard isVisible, !immediately, !reduceMotion else { finish(); return }
        var destination = frame
        destination.origin.y += travelDistance
        animateDismissal(to: destination, completion: finish)
        // AppKit can leave a completed, transparent window without delivering
        // the animation completion, which would stall the panel coordinator.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: finish)
    }

    func animateDismissal(to destination: NSRect, completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().setFrame(destination, display: true)
            animator().alphaValue = 0
        } completionHandler: { completion() }
    }

}

struct LightweightPanelSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            content
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false))
        }
    }
}

final class DeviceSheetPanelController: NSWindowController, NSWindowDelegate {
    private weak var model: CenterModel?
    let kind = CenterSheet.newDevice
    let deviceID: String? = nil
    init(model: CenterModel) {
        self.model = model
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: NewDeviceView.sheetSize),
                            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.installFrostedContent(NSHostingView(rootView: NewDeviceView(model: model, startAtDeviceSetup: true) { [weak model] completion in
            model?.dismissDevicePanel(after: completion)
        }.environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
         .preferredColorScheme(model.colorScheme)))
        super.init(window: panel)
    }
    required init?(coder: NSCoder) { nil }
    func present(relativeTo parent: NSWindow) {
        guard let panel = window else { return }
        parent.beginSheet(panel) { [weak self] _ in
            guard let self, self.model?.deviceSheetPanel === self else { return }
            self.model?.dismissDevicePanel()
        }
    }
    func dismissPanel(immediately: Bool = false, completion: @escaping () -> Void = {}) {
        if let panel = window { panel.sheetParent?.endSheet(panel); panel.orderOut(nil) }
        completion()
    }
}

struct PanelCloseButton: View {
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                .foregroundStyle(WbColor.textSecondary).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.borderless).help(label).accessibilityLabel(label)
    }
}

/// Anchor the transient task list to the footer button, including after a resize.
struct TaskButtonAnchor: NSViewRepresentable {
    let model: CenterModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        model.taskButtonAnchor = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

final class TaskPanelController: NSObject {
    private weak var model: CenterModel?
    private let panel: MikoFloatingGlassPanel
    private let hosting: NSHostingView<AnyView>
    private(set) var window: NSWindow?
    private var afterClose: (() -> Void)?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var deactivateObserver: NSObjectProtocol?

    init(model: CenterModel) {
        self.model = model
        panel = MikoGlassPanelSurface.makeFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 270))
        hosting = NSHostingView(rootView: AnyView(TaskCenterView(model: model).frame(width: 360, height: 270)))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = MikoGlassPanelSurface.makeBackdrop(content: hosting, cornerRadius: 18)
        window = panel
        super.init()
    }

    deinit {
        removeMonitors()
    }

    func showWindow(_ owner: NSWindow?) {
        panel.appearance = model?.windowAppearance
        guard let owner, owner.isVisible, !owner.isMiniaturized, let content = owner.contentView else {
            panel.parent?.removeChildWindow(panel)
            panel.center()
            installMonitors()
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let anchorRect: NSRect
        if let button = model?.taskButtonAnchor, button.window === owner {
            anchorRect = owner.convertToScreen(button.convert(button.bounds, to: nil))
        } else {
            // Menu commands can originate in a window without the library footer.
            let bottom = content.isFlipped ? content.bounds.maxY - 24 : content.bounds.minY + 24
            let rect = NSRect(x: content.bounds.minX + 30, y: bottom, width: 1, height: 1)
            anchorRect = owner.convertToScreen(content.convert(rect, to: nil))
        }
        let size = NSSize(width: 360, height: 270)
        var x = anchorRect.minX
        var y = anchorRect.maxY + 8
        if let visible = (owner.screen ?? NSScreen.main)?.visibleFrame {
            x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
            y = min(max(y, visible.minY + 8), visible.maxY - size.height - 8)
        }
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        if panel.parent !== owner {
            panel.parent?.removeChildWindow(panel)
            owner.addChildWindow(panel, ordered: .above)
        }
        installMonitors()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
    }

    func close() {
        hideAndNotify()
    }

    func dismissPanel(completion: @escaping () -> Void = {}) {
        guard panel.isVisible else { completion(); return }
        afterClose = completion
        hideAndNotify()
    }

    private func hideAndNotify() {
        removeMonitors()
        let wasVisible = panel.isVisible
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if let completion = afterClose {
            afterClose = nil
            completion()
        } else if wasVisible {
            model?.taskPanelDidClose()
        }
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.window === self.panel { return event }
            if let button = self.model?.taskButtonAnchor,
               button.window === event.window,
               button.bounds.contains(button.convert(event.locationInWindow, from: nil)) {
                return event
            }
            self.close()
            return event
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible, event.window === self.panel, event.keyCode == 53 else { return event }
            self.close()
            return nil
        }
        deactivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.close()
        }
    }

    private func removeMonitors() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor); self.localMouseMonitor = nil }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor); self.globalMouseMonitor = nil }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor); self.localKeyMonitor = nil }
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver); self.deactivateObserver = nil }
    }
}

/// A Spotlight-like search panel uses the native window shadow, with no grey
/// modal mask over the application. It dismisses when another window is used.
final class PaletteWindowController: NSWindowController, NSWindowDelegate {
    private let model: CenterModel
    private var subscription: AnyCancellable?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    init(model: CenterModel) {
        self.model = model
        let panel = LightweightPanel(size: NSSize(width: 600, height: 450))
        super.init(window: panel)
        panel.delegate = self
        let host = GlassPanelHostingView(rootView: CommandPaletteView(model: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = MikoGlassPanelSurface.makeBackdrop(content: host, cornerRadius: 22)
        subscription = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                guard let self, let window = self.window,
                      (window as? LightweightPanel)?.isDismissing != true else { return }
                if window.appearance?.name != self.model.windowAppearance?.name {
                    window.appearance = self.model.windowAppearance
                }
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if (self.window as? LightweightPanel)?.isDismissing == true { return nil }
            if event.modifierFlags.contains(.command) {
                if event.charactersIgnoringModifiers == "w" { self.model.hidePalette(); return nil }
                return event
            }
            return self.model.handleShortcutEvent(event) ? nil : event
        }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.model.hidePalette()
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, self.model.paletteOpen, event.window !== self.window { self.model.hidePalette() }
            return event
        }
    }
    required init?(coder: NSCoder) { nil }
    func present(relativeTo parent: NSWindow?) {
        guard let window else { return }
        let usableParent = parent.flatMap {
            ($0.isVisible && !$0.isMiniaturized && !($0 is MikoFloatingGlassPanel)) ? $0 : nil
        }
        (window as? LightweightPanel)?.preparePosition(window.centeredOrigin(relativeTo: usableParent, size: window.frame.size))
        window.appearance = model.windowAppearance
        window.title = model.text("命令搜索", "Command search")
        window.contentView?.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.identifier?.rawValue == "palette-search" { return field }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        if let content = window.contentView, let field = find(content) {
            // Clear synchronously before the first keystroke. A delayed selectAll
            // can select the first typed character and let the next replace it.
            field.stringValue = model.paletteQuery
            if let editor = field.currentEditor() as? NSTextView { editor.string = model.paletteQuery }
            window.initialFirstResponder = field
            (window as? LightweightPanel)?.showAnimated()
            if window.firstResponder !== field && window.firstResponder !== field.currentEditor() {
                window.makeFirstResponder(field)
            }
        } else { (window as? LightweightPanel)?.showAnimated() }
        if let usableParent, usableParent !== window, window.parent !== usableParent {
            window.parent?.removeChildWindow(window)
            usableParent.addChildWindow(window, ordered: .above)
        } else if usableParent == nil {
            window.parent?.removeChildWindow(window)
        }
    }
    func dismissPanel(immediately: Bool = false, completion: @escaping () -> Void = {}) {
        guard let panel = window as? LightweightPanel else { completion(); return }
        panel.hideAnimated(immediately: immediately) {
            panel.parent?.removeChildWindow(panel)
            completion()
        }
    }

    func windowWillClose(_ notification: Notification) { model.hidePalette() }
    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
    }
}
