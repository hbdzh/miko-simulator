// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI

/// Shared by every hosting root, including independent auxiliary windows.
extension CenterModel {
    var colorScheme: ColorScheme? {
        switch appearance {
        case 1: .light
        case 2: .dark
        default: nil
        }
    }

    var windowAppearance: NSAppearance? { Self.appearanceOverride(for: appearance) }

    static func appearanceOverride(for mode: Int) -> NSAppearance? {
        switch mode {
        case 1: NSAppearance(named: .aqua)
        case 2: NSAppearance(named: .darkAqua)
        default: nil
        }
    }
}

extension NSWindow {
    func configureWorkspaceHeader(identifier: String) {
        let toolbar = NSToolbar(identifier: identifier)
        toolbar.displayMode = .iconOnly
        configureWorkspaceHeader(toolbar: toolbar)
    }

    /// Keep the full-size surface under the transparent titlebar while document views stay below the header.
    func configureWorkspaceHeader(toolbar: NSToolbar? = nil) {
        workspaceHeaderToolbar = toolbar
        let frosted = MikoWindowBlur.shared.isEnabled
        self.toolbar = frosted ? nil : toolbar
        toolbarStyle = .unified
        styleMask.insert(.fullSizeContentView)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isOpaque = !frosted
        backgroundColor = frosted ? .clear : NSColor(WbColor.surface)
        (contentView as? WindowSurfaceView)?.updateSurface()
    }
}

/// Host workspace controls in the native title bar when opaque, or inline at the top of the
/// frosted full-window surface when blur is enabled (avoiding macOS Tahoe's toolbar blur cutout).
struct WorkspaceTitlebar<Content: View>: View {
    @ObservedObject private var blur = MikoWindowBlur.shared
    @ViewBuilder var content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) { self.content = content }

    var body: some View {
        if blur.isEnabled {
            content()
                .padding(.leading, 78)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()))
        } else {
            NativeWorkspaceTitlebar(content: content)
                .frame(height: 0)
        }
    }
}

private struct NativeWorkspaceTitlebar<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: () -> Content
    @Environment(\.locale) private var locale

    func makeNSView(context: Context) -> Attachment {
        Attachment(root: content().environment(\.locale, locale).tint(WbColor.accent))
    }
    func updateNSView(_ view: Attachment, context: Context) {
        view.host.rootView = AnyView(content().environment(\.locale, locale).tint(WbColor.accent))
    }
    static func dismantleNSView(_ view: Attachment, coordinator: ()) {
        view.detach()
    }

    final class Attachment: NSView {
        let host: NSHostingView<AnyView>
        private let accessory = NSTitlebarAccessoryViewController()
        private weak var owner: NSWindow?

        init(root: some View) {
            host = NSHostingView(rootView: AnyView(root))
            super.init(frame: .zero)
            host.sizingOptions = []
            accessory.layoutAttribute = .right
            accessory.view = host
        }
        required init?(coder: NSCoder) { nil }

        func detach() {
            if let owner, let index = owner.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                owner.removeTitlebarAccessoryViewController(at: index)
            }
            owner = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard owner !== window else { return }
            detach()
            owner = window.flatMap { $0.styleMask.contains(.titled) ? $0 : nil }
            if let window = owner {
                sizeHeader()
                window.addTitlebarAccessoryViewController(accessory)
            }
        }
        override func layout() {
            super.layout()
            sizeHeader()
        }
        private func sizeHeader() {
            guard let owner else { return }
            guard let close = owner.standardWindowButton(.closeButton) else { return }
            let control = close.convert(close.bounds, to: nil)
            let height = 2 * (owner.frame.height - control.midY)
            let size = NSSize(width: max(0, owner.frame.width - 78), height: height)
            if host.frame.size != size { host.setFrameSize(size) }
        }
    }
}

/// A retained, nonmodal settings window keeps both the current pane and edits
/// when closed. Cmd+, always raises this one instance.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model: CenterModel
    private var subscriptions = Set<AnyCancellable>()

    init(model: CenterModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 620, height: 420)
        window.collectionBehavior.insert(.fullScreenNone)
        window.isReleasedWhenClosed = false
        window.configureWorkspaceHeader(identifier: "miko.preferences")
        super.init(window: window)
        window.delegate = self
        let host = NSHostingView(rootView: SettingsView(model: model, onClose: { [weak self] in self?.close() }))
        host.sizingOptions = []
        window.installFrostedContent(host)
        for event in [NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification, object: window),
                      NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)] {
            event.sink { [weak self] _ in self?.fitToScreenIfNeeded() }.store(in: &subscriptions)
        }
        model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateChrome() }
        }.store(in: &subscriptions)
        updateChrome()
    }
    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        if model.settingsShowsImages { model.finishImageManagement() }
        model.syncActivationPolicy(closing: window)
    }

    private func fitToScreenIfNeeded() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let available = screen.visibleFrame
        let frame = window.frame
        let width = min(frame.width, available.width)
        let height = min(frame.height, available.height)
        let x = min(max(frame.minX, available.minX), available.maxX - width)
        let y = min(max(frame.minY, available.minY), available.maxY - height)
        let fitted = NSRect(x: x, y: y, width: width, height: height)
        if frame != fitted { window.setFrame(fitted, display: true) }
    }

    private func updateChrome() {
        window?.title = model.text("设置", "Settings")
        if window?.appearance?.name != model.windowAppearance?.name { window?.appearance = model.windowAppearance }
    }
}

final class CenterToolbarController: NSObject, NSToolbarDelegate {
    private let model: CenterModel
    private weak var window: NSWindow?
    private var subscriptions = Set<AnyCancellable>()
    private let toolbar = NSToolbar(identifier: "miko.library")
    private var toolbarObserver: NSKeyValueObservation?

    init(model: CenterModel, window: NSWindow) {
        self.model = model
        self.window = window
        model.centerWindow = window
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.isVisible = false
        window.configureWorkspaceHeader(toolbar: toolbar)
        model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.update() }
        }.store(in: &subscriptions)
        update()
        // NavigationSplitView may install its own toolbar after attaching.
        toolbarObserver = window.observe(\.toolbar, options: [.new]) { [weak self] observed, _ in
            guard let self, !MikoWindowBlur.shared.isEnabled, observed.toolbar !== self.toolbar else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !MikoWindowBlur.shared.isEnabled, let window = self.window, window.toolbar !== self.toolbar else { return }
                window.toolbar = self.toolbar
            }
        }
    }
    private func update() {
        window?.appearance = model.windowAppearance
        window?.title = model.text("miko 模拟器 · 应用中心", "miko simulator · App Center")
        let frosted = MikoWindowBlur.shared.isEnabled
        if let window, !frosted, window.toolbar !== toolbar { window.toolbar = toolbar }
        if let window {
            window.isOpaque = !frosted
            window.backgroundColor = frosted ? .clear : NSColor(WbColor.surface)
        }
        toolbar.isVisible = !frosted && !model.isEmptyDeviceLibrary
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return [.flexibleSpace]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

}

/// Installs chrome for production and hosted UI tests through the same path.
struct CenterWindowChrome: NSViewRepresentable {
    let model: CenterModel
    func makeNSView(context: Context) -> Attachment { Attachment(model: model) }
    func updateNSView(_ view: Attachment, context: Context) {}
    final class Attachment: NSView {
        let model: CenterModel
        var chrome: CenterToolbarController?
        init(model: CenterModel) { self.model = model; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, window.styleMask.contains(.titled), chrome == nil {
                chrome = CenterToolbarController(model: model, window: window)
            }
        }
    }
}
