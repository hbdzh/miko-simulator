// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Shared search appearance and editing semantics for every search/filter UI.
/// AppKit owns the rounded bezel, editor geometry, cancel button and focus ring.
struct NativeSearchField: NSViewRepresentable {
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Binding var text: String
    let placeholder: String
    let identifier: String
    var focusRequest = 0
    var focusOnMount = false
    var canFocus: () -> Bool = { true }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NativeSearchContainer {
        let view = NativeSearchContainer()
        if focusOnMount { view.focusOnAttach = canFocus }
        view.applyBlur(blur.isEnabled)
        view.field.delegate = context.coordinator
        return view
    }
    func updateNSView(_ view: NativeSearchContainer, context: Context) {
        context.coordinator.parent = self
        let field = view.field
        field.identifier = .init(identifier)
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.isEnabled = context.environment.isEnabled
        view.applyBlur(blur.isEnabled, enabled: context.environment.isEnabled)
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            if field.isEnabled && canFocus() {
                DispatchQueue.main.async { [weak field, weak coordinator = context.coordinator] in
                    guard let field, let coordinator, field.isEnabled,
                          coordinator.parent.canFocus() else { return }
                    field.window?.makeFirstResponder(field)
                }
            }
        }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NativeSearchField
        var focusRequest: Int
        init(_ parent: NativeSearchField) { self.parent = parent; focusRequest = parent.focusRequest }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }
    }
}

final class NativeSearchContainer: NSView {
    let field = NSSearchField()
    var focusOnAttach: (() -> Bool)?
    private var stockCell: NSSearchFieldCell?
    private let glassCell: GlassSearchCell = {
        let cell = GlassSearchCell()
        cell.isEditable = true
        cell.isSelectable = true
        cell.isBezeled = true
        cell.bezelStyle = .roundedBezel
        cell.controlSize = .large
        cell.font = .systemFont(ofSize: 13)
        cell.sendsSearchStringImmediately = true
        return cell
    }()
    private var frosted = false
    private var enabled = true

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerAppearance()
        guard let window, let focusOnAttach else { return }
        self.focusOnAttach = nil
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, focusOnAttach() else { return }
            window.makeFirstResponder(self.field)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerAppearance()
    }

    override func layout() {
        super.layout()
        if frosted {
            layer?.cornerRadius = bounds.height / 2
        }
    }

    func applyBlur(_ frosted: Bool, enabled: Bool = true) {
        let modeChanged = self.frosted != frosted
        self.frosted = frosted
        self.enabled = enabled
        if modeChanged {
            let value = field.stringValue
            let placeholder = field.placeholderString
            let identifier = field.identifier
            let a11y = field.accessibilityLabel()
            if frosted {
                field.cell = glassCell
                field.isBezeled = true
                field.bezelStyle = .roundedBezel
                field.drawsBackground = false
                field.focusRingType = .exterior
            } else {
                if let stockCell { field.cell = stockCell }
                field.isBezeled = true
                field.bezelStyle = .roundedBezel
                field.drawsBackground = true
                field.backgroundColor = NSColor(WbColor.raised)
                field.focusRingType = .exterior
                layer?.backgroundColor = nil
                layer?.borderWidth = 0
                layer?.cornerRadius = 0
            }
            field.placeholderString = placeholder
            field.stringValue = value
            field.identifier = identifier
            if let a11y { field.setAccessibilityLabel(a11y) }
            field.isEnabled = enabled
        }
        if frosted {
            wantsLayer = true
            layer?.cornerRadius = bounds.height / 2
        }
        updateLayerAppearance()
    }

    private func updateLayerAppearance() {
        guard frosted else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let alpha: CGFloat = enabled ? 1.0 : 0.55
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.10 * alpha)
                : NSColor.labelColor.withAlphaComponent(0.06 * alpha)).cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.14 * alpha)
                : NSColor.labelColor.withAlphaComponent(0.10 * alpha)).cgColor
            layer?.borderWidth = 0.75
        }
    }

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        if #available(macOS 14.0, *) { clipsToBounds = false }
        stockCell = field.cell as? NSSearchFieldCell
        field.sendsSearchStringImmediately = true
        field.controlSize = .large
        field.font = .systemFont(ofSize: 13)
        // Borderless mode breaks the native editor insets and rounded focus mask.
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .exterior
        field.drawsBackground = true
        field.backgroundColor = NSColor(WbColor.raised)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }
}

/// AppKit still owns the search icon, editor insets, clear button, and focus mask;
/// omitting only the opaque bezel lets the translucent pill container show through.
private final class GlassSearchCell: NSSearchFieldCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawFocusRingMask(withFrame cellFrame: NSRect, in controlView: NSView) {
        let radius = cellFrame.height / 2
        NSBezierPath(roundedRect: cellFrame, xRadius: radius, yRadius: radius).fill()
    }
}
