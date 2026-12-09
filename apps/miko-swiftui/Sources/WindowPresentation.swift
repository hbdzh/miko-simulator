// SPDX-License-Identifier: GPL-3.0-only
import AppKit

extension NSWindow {
    /// Place a new presentation before ordering it front. An already visible
    /// workspace keeps the position the user chose.
    func centeredOrigin(relativeTo owner: NSWindow?, size: NSSize) -> NSPoint {
        let visible = (owner?.screen ?? NSScreen.main)?.visibleFrame ?? owner?.frame ?? frame
        let reference = owner?.frame ?? visible
        return NSPoint(x: max(visible.minX, min(reference.midX - size.width / 2, visible.maxX - size.width)),
                       y: max(visible.minY, min(reference.midY - size.height / 2, visible.maxY - size.height)))
    }

    func positionForOpening(relativeTo owner: NSWindow?) {
        guard !isVisible, !isMiniaturized, owner !== self else { return }
        let visibleOwner = owner.flatMap { ($0.isVisible && !$0.isMiniaturized) ? $0 : nil }
        setFrameOrigin(centeredOrigin(relativeTo: visibleOwner, size: frame.size))
    }
}

/// Keep synchronous decisions (including windowShouldClose) synchronous while
/// presenting the dialog as a native sheet on the originating window.
private func runOwnedSheet(_ sheet: NSWindow, owner: NSWindow,
                           begin: (NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void) -> NSApplication.ModalResponse {
    var parent = owner
    while let attached = parent.attachedSheet { parent = attached }
    var result: NSApplication.ModalResponse?
    begin(parent) { response in
        result = response
        if NSApp.modalWindow === sheet { NSApp.stopModal(withCode: response) }
    }
    if let result { return result }
    return NSApp.runModal(for: sheet)
}

extension NSSavePanel {
    func runOwnedModal(for owner: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow) -> NSApplication.ModalResponse {
        guard let owner else { return runModal() }
        return runOwnedSheet(self, owner: owner, begin: beginSheetModal(for:completionHandler:))
    }
}

extension NSAlert {
    @discardableResult
    func runOwnedModal(for owner: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow) -> NSApplication.ModalResponse {
        guard let owner else { return runModal() }
        return runOwnedSheet(window, owner: owner, begin: beginSheetModal(for:completionHandler:))
    }
}
