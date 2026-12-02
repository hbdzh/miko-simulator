// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreGraphics

let specs = Array(repeating: DeviceWindowLayoutSpec(aspect: 0.6, side: 50, decorations: 30, minimumHeight: 180), count: 4)
for screen in [CGRect(x: -1600, y: 0, width: 1600, height: 900), CGRect(x: 0, y: -200, width: 1440, height: 900)] {
    let frames = DeviceWindowLayout.frames(specs: specs, visible: screen)!
    precondition(frames.count == 4 && frames.allSatisfy { screen.contains($0) })
    for a in frames.indices { for b in frames.indices where a < b { precondition(!frames[a].intersects(frames[b])) } }
}
precondition(DeviceWindowLayout.frames(specs: specs, visible: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
print("Window layout tests passed")
