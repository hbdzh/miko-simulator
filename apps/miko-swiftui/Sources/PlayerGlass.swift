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

/// Resolves the surface again when AppKit changes the window's effective appearance.
class WindowSurfaceView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        updateSurface()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurface()
    }

    private func updateSurface() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(WbColor.surface).cgColor
        }
    }
}

extension NSWindow {
    func useContentTitlebar() {
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        backgroundColor = NSColor(WbColor.surface)
    }

    func installFrostedContent(_ hosting: NSView) {
        useContentTitlebar()
        let background = WindowSurfaceView()
        contentView = background
        hosting.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(hosting)
        NSLayoutConstraint.activate([NSLayoutConstraint.Attribute.leading, .trailing, .top, .bottom].map {
            NSLayoutConstraint(item: hosting, attribute: $0, relatedBy: .equal,
                               toItem: contentLayoutGuide, attribute: $0, multiplier: 1, constant: 0)
        })
    }
}

struct PlayerGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content.background(WbColor.raised, in: shape).overlay(shape.strokeBorder(WbColor.borderDefault).allowsHitTesting(false))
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
