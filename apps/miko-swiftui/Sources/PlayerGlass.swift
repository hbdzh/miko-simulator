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
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let base = content
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 3)
        if #available(macOS 26.0, *) {
            base
                .background {
                    Capsule()
                        .fill(.thinMaterial)
                        .overlay {
                            Capsule().fill(colorScheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.46))
                        }
                }
                .glassEffect(colorScheme == .dark ? .regular : .clear.tint(.white.opacity(0.22)), in: Capsule())
                .contentShape(Capsule())
                .gesture(WindowDragGesture())
        } else {
            base
                .background {
                    Capsule().fill(.regularMaterial)
                        .contentShape(Capsule())
                        .gesture(WindowDragGesture())
                }
                .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false) }
        }
    }
}

@available(macOS 26.0, *)
private final class AdaptiveGlassEffectView: NSGlassEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyGlassAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyGlassAppearance()
    }

    private func applyGlassAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            style = .regular
            tintColor = nil
        } else {
            style = .clear
            tintColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22)
        }
    }
}

private final class FrostedGlassContainerView: NSView {
    private let effectView = NSVisualEffectView()
    private let tintView = PassThroughTintView()
    private let fullEffect: Bool

    init(content: NSView, cornerRadius: CGFloat, mask: NSImage, fullEffect: Bool) {
        self.fullEffect = fullEffect
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        effectView.material = MikoWindowBlur.frostedMaterial
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = mask
        effectView.translatesAutoresizingMaskIntoConstraints = false
        tintView.wantsLayer = true
        tintView.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)
        addSubview(tintView)
        addSubview(content)
        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectView.alphaValue = fullEffect ? 1.0 : (isDark ? 0.50 : 0.86)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = (isDark
                ? NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 0.25)
                : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.44)).cgColor
        }
    }
}

final class MikoFloatingGlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum MikoGlassPanelSurface {
    static func makeFloatingPanel(contentRect: NSRect, level: NSWindow.Level = .popUpMenu, activates: Bool = false) -> MikoFloatingGlassPanel {
        let panel = MikoFloatingGlassPanel(contentRect: contentRect,
                                           styleMask: activates ? [.borderless] : [.nonactivatingPanel, .borderless],
                                           backing: .buffered, defer: false)
        panel.level = level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }

    static func makeBackdrop(content: NSView, cornerRadius: CGFloat) -> NSView {
        let mask = roundedMask(cornerRadius: cornerRadius)
        if #available(macOS 26.0, *) {
            let glass = AdaptiveGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.contentView = FrostedGlassContainerView(content: content, cornerRadius: cornerRadius, mask: mask, fullEffect: false)
            return glass
        }
        return FrostedGlassContainerView(content: content, cornerRadius: cornerRadius, mask: mask, fullEffect: true)
    }

    private static func roundedMask(cornerRadius: CGFloat) -> NSImage {
        let side = cornerRadius * 2 + 4
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius + 1, left: cornerRadius + 1, bottom: cornerRadius + 1, right: cornerRadius + 1)
        image.resizingMode = .stretch
        return image
    }
}

extension Font {
    static let windowHeading = Font.system(size: 22, weight: .semibold)
}

/// App-wide toggle synchronizing behind-window frosted glass blur across AppKit and SwiftUI surfaces.
final class MikoWindowBlur: ObservableObject {
    static let shared = MikoWindowBlur()
    static let frostedMaterial: NSVisualEffectView.Material = .underWindowBackground
    static let frostedSurfaceTintAlpha: CGFloat = 0.52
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
        view.material = MikoWindowBlur.frostedMaterial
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
            tintView.layer?.backgroundColor = NSColor(WbColor.surface).withAlphaComponent(MikoWindowBlur.frostedSurfaceTintAlpha).cgColor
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
            effect.material = MikoWindowBlur.frostedMaterial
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
            material = MikoWindowBlur.frostedMaterial
            state = .active
        } else {
            blendingMode = .withinWindow
            material = .windowBackground
            state = .inactive
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = frosted
                ? NSColor(WbColor.surface).withAlphaComponent(MikoWindowBlur.frostedSurfaceTintAlpha).cgColor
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
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fill: AnyShapeStyle = if blur.isEnabled {
            AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.56))
        } else {
            AnyShapeStyle(WbColor.raised)
        }
        let border = blur.isEnabled
            ? (colorScheme == .dark ? Color.white.opacity(0.12) : Color.primary.opacity(0.10))
            : WbColor.borderDefault
        content
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(border).allowsHitTesting(false))
    }
}

enum WbControlChrome {
    static func fill(blur: Bool, colorScheme: ColorScheme, pressed: Bool = false) -> AnyShapeStyle {
        if blur {
            if colorScheme == .dark {
                return AnyShapeStyle(Color.white.opacity(pressed ? 0.18 : 0.10))
            }
            return AnyShapeStyle(Color.primary.opacity(pressed ? 0.13 : 0.07))
        }
        if colorScheme == .dark {
            return AnyShapeStyle(WbColor.control)
        }
        return AnyShapeStyle(pressed ? WbColor.control : WbColor.raised)
    }

    static func border(blur: Bool, colorScheme: ColorScheme) -> Color {
        if blur {
            return colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.10)
        }
        return colorScheme == .dark ? WbColor.borderSubtle : WbColor.borderDefault
    }
}

struct WbTextFieldStyle: TextFieldStyle {
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme

    func _body(configuration: TextField<Self._Label>) -> some View {
        if blur.isEnabled {
            let fill = colorScheme == .dark ? Color.white.opacity(0.10) : Color.primary.opacity(0.06)
            let border = colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.10)
            configuration
                .textFieldStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(fill, in: RoundedRectangle(cornerRadius: WbRadius.sm, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WbRadius.sm, style: .continuous)
                        .strokeBorder(border, lineWidth: 0.75)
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

struct AvoSlimProgressBar: View {
    let value: Double?
    var trackColor: Color = Color.primary.opacity(0.10)
    var fillColor: Color = WbColor.accent

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                if let value {
                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(6, width * min(max(value, 0), 1)))
                        .animation(.easeOut(duration: 0.25), value: value)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.25) / 1.25
                        let eased = cycle < 0.5 ? 2 * cycle * cycle : 1 - pow(-2 * cycle + 2, 2) / 2
                        let phase = -0.34 + 1.38 * eased
                        Capsule()
                            .fill(fillColor)
                            .frame(width: width * 0.34)
                            .offset(x: width * phase)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 4)
    }
}
