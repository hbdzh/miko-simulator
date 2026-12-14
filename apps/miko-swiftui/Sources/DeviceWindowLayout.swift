// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreGraphics

struct DeviceWindowLayoutSpec {
    let aspect: CGFloat
    let side: CGFloat
    let decorations: CGFloat
    let minimumHeight: CGFloat
}

enum DeviceWindowLayout {
    /// Keep the restored top edge and video aspect when a display disappears
    /// or its usable area changes. Screen coordinates may be negative.
    static func restored(_ frame: CGRect, spec: DeviceWindowLayoutSpec, visible: CGRect) -> CGRect {
        let limit = floor(min(visible.height - spec.decorations, (visible.width - spec.side) / spec.aspect))
        let height = max(spec.minimumHeight, min(frame.height - spec.decorations, limit))
        let size = CGSize(width: round(height * spec.aspect) + spec.side, height: height + spec.decorations)
        let x = max(visible.minX, min(frame.minX, visible.maxX - size.width))
        let top = min(visible.maxY, max(frame.maxY, visible.minY + size.height))
        return CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    /// Keep the standard window buttons and native player actions side by side,
    /// including when the removable sidebar is collapsed.
    static func minimumVideoHeight(aspect: CGFloat, nativeControlsWidth: CGFloat) -> CGFloat {
        guard nativeControlsWidth > 0 else { return 180 }
        return max(180, ceil((84 + nativeControlsWidth) / aspect))
    }

    /// Fits all windows into one display's visible frame, preserving each
    /// player's content aspect and fixed sidebar/titlebar dimensions.
    static func frames(specs: [DeviceWindowLayoutSpec], visible: CGRect, gap: CGFloat = 12) -> [CGRect]? {
        guard !specs.isEmpty, visible.width > 0, visible.height > 0 else { return nil }
        var best: (score: CGFloat, frames: [CGRect])?
        for columns in 1...specs.count {
            let rows = (specs.count + columns - 1) / columns
            let width = (visible.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
            let height = (visible.height - CGFloat(rows - 1) * gap) / CGFloat(rows)
            guard width > 0, height > 0 else { continue }
            var frames: [CGRect] = []
            var score = CGFloat.greatestFiniteMagnitude
            for (index, spec) in specs.enumerated() {
                guard spec.aspect > 0 else { frames.removeAll(); break }
                let contentHeight = floor(min(height - spec.decorations, (width - spec.side) / spec.aspect))
                guard contentHeight >= spec.minimumHeight else { frames.removeAll(); break }
                let size = CGSize(width: round(contentHeight * spec.aspect) + spec.side,
                                  height: contentHeight + spec.decorations)
                let col = index % columns, row = index / columns
                let x = visible.minX + CGFloat(col) * (width + gap) + (width - size.width) / 2
                let y = visible.maxY - CGFloat(row) * (height + gap) - size.height
                frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
                score = min(score, contentHeight)
            }
            if frames.count == specs.count && score > (best?.score ?? -.infinity) { best = (score, frames) }
        }
        return best?.frames
    }
}
