// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum DeviceFormatting {
    static func created(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }

    static func modeName(_ mode: String?, language: Int) -> String {
        let chinese: String
        let english: String
        switch mode {
        case "magisk": (chinese, english) = ("完整 Root", "Full root")
        case "adb": (chinese, english) = ("Shell root", "Shell root")
        case "none": (chinese, english) = ("无 Root", "Not rooted")
        default: (chinese, english) = ("未标记", "Not tagged")
        }
        return language == 0 ? english : chinese
    }

    static func when(_ raw: String?, language: Int) -> String {
        guard let date = created(raw) else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language == 0 ? "en_US_POSIX" : "zh_CN")
        formatter.dateFormat = language == 0 ? "MMM d, HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}
