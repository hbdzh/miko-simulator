// SPDX-License-Identifier: GPL-3.0-only

/// Local camera edits are compared with the last acknowledged device value.
struct DeviceCameraDraft: Equatable {
    var back: String
    var front: String
    var backFile: String = ""
    var frontFile: String = ""
    var backDevice: String = ""
    var frontDevice: String = ""

    static func decode(back: String, front: String) -> DeviceCameraDraft {
        func source(_ value: String) -> (kind: String, file: String, device: String) {
            if value.hasPrefix("mac:") { return ("mac", "", String(value.dropFirst(4))) }
            for (prefix, kind) in [("imagefile:", "image"), ("videofile:", "video")] {
                if value.hasPrefix(prefix) { return (kind, String(value.dropFirst(prefix.count)), "") }
            }
            return (value, "", "")
        }
        let b = source(back), f = source(front)
        return DeviceCameraDraft(back: b.kind, front: f.kind, backFile: b.file, frontFile: f.file,
                                 backDevice: b.device, frontDevice: f.device)
    }
}

struct DeviceCameraEdits {
    var draft = DeviceCameraDraft(back: "default", front: "default")
    private(set) var saved: DeviceCameraDraft?
    var hasChanges: Bool { saved != nil && draft != saved }

    mutating func load(_ value: DeviceCameraDraft) { saved = value; draft = value }
    mutating func revert() { if let saved { draft = saved } }
    mutating func acknowledge(_ value: DeviceCameraDraft, submitted: DeviceCameraDraft) {
        saved = value
        if draft == submitted { draft = value }
    }
}
