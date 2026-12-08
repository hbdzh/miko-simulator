// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// AppKit's window buttons hosted inside the player's floating control strip.
struct FloatingWindowButtons: NSViewRepresentable {
    let fullscreen: Bool
    let toggleFullscreen: () -> Void

    final class Actions: NSObject {
        var toggleFullscreen: () -> Void
        init(_ toggle: @escaping () -> Void) { toggleFullscreen = toggle }
        @objc func close(_ sender: NSButton) { sender.window?.performClose(sender) }
        @objc func minimize(_ sender: NSButton) { sender.window?.miniaturize(sender) }
        @objc func toggle(_ sender: NSButton) { toggleFullscreen() }
    }

    func makeCoordinator() -> Actions { Actions(toggleFullscreen) }

    func makeNSView(context: Context) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        let buttons: [(NSWindow.ButtonType, Selector)] = [
            (.closeButton, #selector(Actions.close(_:))),
            (.miniaturizeButton, #selector(Actions.minimize(_:))),
            (.zoomButton, #selector(Actions.toggle(_:)))
        ]
        for (type, action) in buttons {
            if let button = NSWindow.standardWindowButton(type, for: [.titled, .closable, .miniaturizable, .resizable]) {
                button.target = context.coordinator
                button.action = action
                stack.addArrangedSubview(button)
            }
        }
        return stack
    }

    func updateNSView(_ stack: NSStackView, context: Context) {
        context.coordinator.toggleFullscreen = toggleFullscreen
        (stack.arrangedSubviews[1] as? NSButton)?.isEnabled = !fullscreen
    }
}

struct FloatingPlayerBarStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 3)
            .background {
                Capsule().fill(.regularMaterial)
                    .contentShape(Capsule())
                    .gesture(WindowDragGesture())
            }
            .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false) }
    }
}

extension Font {
    static let windowHeading = Font.system(size: 22, weight: .semibold)
}

/// App-wide toggle synchronizing behind-window frosted glass blur across AppKit and SwiftUI surfaces.
final class MikoWindowBlur: ObservableObject {
    static let shared = MikoWindowBlur()
    @Published private(set) var isEnabled = false

    func setEnabled(_ enabled: Bool) {
        let apply = { [weak self] in
            guard let self, self.isEnabled != enabled else { return }
            self.isEnabled = enabled
            Self.applyToAllWindows()
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    static func applyToAllWindows() {
        guard let app = NSApp else { return }
        for window in app.windows {
            apply(to: window)
        }
    }

    static func apply(to window: NSWindow) {
        if let surface = window.contentView as? WindowSurfaceView {
            surface.updateSurface()
        } else {
            let frosted = shared.isEnabled
            if window.styleMask.contains(.titled) && window.backgroundColor != .clear || !frosted {
                window.isOpaque = window.styleMask.contains(.titled) && !frosted
                window.backgroundColor = frosted || !window.styleMask.contains(.titled)
                    ? .clear : NSColor(WbColor.surface)
            }
        }
    }
}

private final class PassThroughTintView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private class FrostedLayerView: NSView {
    private let effectView: NSVisualEffectView = {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .popover
        view.state = .active
        view.autoresizingMask = [.width, .height]
        return view
    }()
    private let tintView: PassThroughTintView = {
        let view = PassThroughTintView()
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        return view
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        effectView.frame = bounds
        tintView.frame = bounds
        addSubview(effectView)
        addSubview(tintView)
        updateTint()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTint()
    }

    override func layout() {
        super.layout()
        effectView.frame = bounds
        tintView.frame = bounds
    }

    func updateTint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = NSColor(WbColor.surface).withAlphaComponent(0.24).cgColor
        }
    }
}

private final class FrostedSheetBackdropView: FrostedLayerView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcile()
    }

    func reconcile() {
        let hostedBySurface = window?.contentView is WindowSurfaceView
        isHidden = hostedBySurface
        updateTint()
        guard !hostedBySurface, let window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
    }
}

struct FrostedSheetBackdrop: NSViewRepresentable {
    var forceEffect = false

    func makeNSView(context: Context) -> NSView {
        if forceEffect {
            let effect = NSVisualEffectView()
            effect.blendingMode = .behindWindow
            effect.material = .popover
            effect.state = .active
            return effect
        }
        return FrostedSheetBackdropView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? FrostedSheetBackdropView)?.reconcile()
    }
}

struct WbWindowSurface: View {
    @ObservedObject private var blur = MikoWindowBlur.shared
    var ignoreSafeArea = true

    var body: some View {
        Group {
            if blur.isEnabled {
                FrostedSheetBackdrop()
                    .allowsHitTesting(false)
            } else {
                WbColor.surface
            }
        }
        .modifier(OptionalIgnoreSafeArea(active: ignoreSafeArea))
        .accessibilityHidden(true)
    }
}

private struct OptionalIgnoreSafeArea: ViewModifier {
    let active: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if active { content.ignoresSafeArea() }
        else { content }
    }
}

extension View {
    func wbWindowSurface(ignoreSafeArea: Bool = true) -> some View {
        background(WbWindowSurface(ignoreSafeArea: ignoreSafeArea))
    }
}

import ObjectiveC

private var workspaceToolbarAssocKey: UInt8 = 0

/// Hosts `NSVisualEffectView` directly as `window.contentView` so `.behindWindow` blur spans the titlebar and content area uniformly.
class WindowSurfaceView: NSVisualEffectView {
    private let tintView: PassThroughTintView = {
        let view = PassThroughTintView()
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        return view
    }()
    private weak var hostedView: NSView?
    private var hostedTopConstraint: NSLayoutConstraint?
    private weak var titlebarButtonContainer: NSView?
    private var trafficLightConstraints: [NSLayoutConstraint] = []
    private var windowObservers: [NSObjectProtocol] = []
    var managesWindowBackground = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        tintView.frame = bounds
        addSubview(tintView)
        updateSurface()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurface()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        if let window {
            let surfaceNames: [Notification.Name] = [
                NSWindow.willEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ]
            let trafficNames: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didBecomeKeyNotification,
            ]
            windowObservers = surfaceNames.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.updateSurface()
                }
            } + trafficNames.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.reconcileTrafficLightsIfNeeded()
                }
            }
        }
        updateSurface()
    }

    override func layout() {
        super.layout()
        tintView.frame = bounds
        reconcileTrafficLightsIfNeeded()
    }

    func attachHostedView(_ hosting: NSView) {
        hostedView = hosting
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        if let guide = window?.contentLayoutGuide as? NSLayoutGuide {
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                hosting.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
                hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        updateSurface()
    }

    private func updateHostedTopConstraint() {
        guard let hostedView else { return }
        hostedTopConstraint?.isActive = false
        let frosted = MikoWindowBlur.shared.isEnabled
        let inlineHeader = frosted && window?.workspaceHeaderToolbar != nil
        let targetTop: NSLayoutYAxisAnchor = if inlineHeader {
            topAnchor
        } else if let guide = window?.contentLayoutGuide as? NSLayoutGuide {
            guide.topAnchor
        } else {
            topAnchor
        }
        let constraint = hostedView.topAnchor.constraint(equalTo: targetTop)
        constraint.isActive = true
        hostedTopConstraint = constraint
    }

    private func reconcileTrafficLightsIfNeeded() {
        guard managesWindowBackground, let window, window.workspaceHeaderToolbar != nil else { return }
        let overlayInSurface = MikoWindowBlur.shared.isEnabled && !window.styleMask.contains(.fullScreen)
        if overlayInSurface {
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
            let hostedIndex = hostedView.flatMap { subviews.firstIndex(of: $0) } ?? -1
            let aligned = !buttons.isEmpty
                && buttons.allSatisfy { $0.superview === self && (subviews.firstIndex(of: $0) ?? -1) > hostedIndex }
                && !trafficLightConstraints.isEmpty
                && trafficLightConstraints.allSatisfy(\.isActive)
            if !aligned {
                reconcileTrafficLights(in: window, overlayInSurface: true)
            }
        } else {
            reconcileTrafficLights(in: window, overlayInSurface: false)
        }
    }

    private func reconcileTrafficLights(in window: NSWindow, overlayInSurface: Bool) {
        let layout: [(NSWindow.ButtonType, CGFloat)] = [
            (.closeButton, 19),
            (.miniaturizeButton, 42),
            (.zoomButton, 65),
        ]
        let buttons = layout.compactMap { type, x in
            window.standardWindowButton(type).map { ($0, x) }
        }
        guard !buttons.isEmpty else { return }
        if titlebarButtonContainer == nil, let superview = buttons[0].0.superview, superview !== self {
            titlebarButtonContainer = superview
        }
        if overlayInSurface {
            let aligned = buttons.allSatisfy { $0.0.superview === self } && !trafficLightConstraints.isEmpty
            if !aligned {
                NSLayoutConstraint.deactivate(trafficLightConstraints)
                trafficLightConstraints.removeAll()
                for (button, x) in buttons {
                    button.translatesAutoresizingMaskIntoConstraints = false
                    if button.superview !== self {
                        addSubview(button, positioned: .above, relativeTo: nil)
                    }
                    trafficLightConstraints.append(contentsOf: [
                        button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: x),
                        button.topAnchor.constraint(equalTo: topAnchor, constant: 19),
                    ])
                }
                NSLayoutConstraint.activate(trafficLightConstraints)
            } else {
                for (button, _) in buttons {
                    addSubview(button, positioned: .above, relativeTo: nil)
                }
            }
        } else if !trafficLightConstraints.isEmpty || buttons.contains(where: { $0.0.superview === self }) {
            NSLayoutConstraint.deactivate(trafficLightConstraints)
            trafficLightConstraints.removeAll()
            guard let container = titlebarButtonContainer else { return }
            for (button, _) in buttons where button.superview !== container {
                button.translatesAutoresizingMaskIntoConstraints = true
                container.addSubview(button)
            }
        }
    }

    func updateSurface() {
        let frosted = MikoWindowBlur.shared.isEnabled
        if frosted {
            blendingMode = .behindWindow
            material = .popover
            state = .active
        } else {
            blendingMode = .withinWindow
            material = .windowBackground
            state = .inactive
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = frosted
                ? NSColor(WbColor.surface).withAlphaComponent(0.24).cgColor
                : NSColor(WbColor.surface).cgColor
        }
        if managesWindowBackground, let window {
            let fullscreen = window.styleMask.contains(.fullScreen)
            let hasWorkspaceToolbar = window.workspaceHeaderToolbar != nil
            let overlayInSurface = frosted && hasWorkspaceToolbar && !fullscreen
            if let workspaceToolbar = window.workspaceHeaderToolbar {
                if !overlayInSurface {
                    reconcileTrafficLights(in: window, overlayInSurface: false)
                }
                if frosted, window.toolbar != nil {
                    window.toolbar = nil
                } else if !frosted, window.toolbar !== workspaceToolbar {
                    window.toolbar = workspaceToolbar
                }
                if overlayInSurface {
                    reconcileTrafficLights(in: window, overlayInSurface: true)
                }
            }
            window.isOpaque = !frosted
            window.backgroundColor = frosted ? .clear : NSColor(WbColor.surface)
        }
        updateHostedTopConstraint()
    }
}

extension NSWindow {
    var workspaceHeaderToolbar: NSToolbar? {
        get { objc_getAssociatedObject(self, &workspaceToolbarAssocKey) as? NSToolbar }
        set { objc_setAssociatedObject(self, &workspaceToolbarAssocKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    func useContentTitlebar() {
        let frosted = MikoWindowBlur.shared.isEnabled
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isOpaque = !frosted
        backgroundColor = frosted ? .clear : NSColor(WbColor.surface)
    }

    func installFrostedContent(_ hosting: NSView) {
        useContentTitlebar()
        let background = WindowSurfaceView()
        contentView = background
        background.attachHostedView(hosting)
    }
}

struct PlayerGlassSurface: ViewModifier {
    @ObservedObject private var blur = MikoWindowBlur.shared
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background(WbColor.raised.opacity(blur.isEnabled ? 0.78 : 1), in: shape)
            .overlay(shape.strokeBorder(blur.isEnabled ? Color.primary.opacity(0.14) : WbColor.borderDefault).allowsHitTesting(false))
    }
}

struct WbTextFieldStyle: TextFieldStyle {
    @ObservedObject private var blur = MikoWindowBlur.shared

    func _body(configuration: TextField<Self._Label>) -> some View {
        if blur.isEnabled {
            configuration
                .textFieldStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
        } else {
            configuration
                .textFieldStyle(.roundedBorder)
        }
    }
}

/// A readable opaque surface above the device canvas.
struct PlayerCanvasGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .foregroundStyle(WbColor.textPrimary)
            .modifier(PlayerGlassSurface(cornerRadius: cornerRadius))
    }
}

enum PlayerScriptControlMetrics {
    static let height: CGFloat = 44
}
