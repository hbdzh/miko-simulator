// SPDX-License-Identifier: GPL-3.0-only
// Report structure and redaction patterns adapted from Avo DiagnosticsReport (Apache-2.0).
import AppKit
import Foundation
import UniformTypeIdentifiers

enum DiagnosticsExport {
    struct DeviceInfo { let id: String; let name: String; let state: String; let api: Int }
    static func choose(model: CenterModel, paths: CenterPaths?, includeAndroidLog: Bool) {
        guard let paths else { model.showError(model.text("尚未取得诊断路径。", "Diagnostic paths are not available yet.")); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "miko-diagnostics.zip"
        panel.message = model.text("报告保存在本机，不会自动发送。日志可能包含个人信息，请在分享前检查。", "The report stays on this Mac. Logs may contain personal information; review them before sharing.")
        guard panel.runOwnedModal() == .OK, let destination = panel.url else { return }
        let devices = model.devices.map { DeviceInfo(id: $0.id, name: $0.name, state: $0.status.state, api: $0.image.api) }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let running = model.devices.filter { $0.running && $0.paused != true }
        var notes = Dictionary(uniqueKeysWithValues: model.devices.filter { !$0.running || $0.paused == true }.map {
            ($0.id, $0.paused == true ? "paused" : "stopped")
        })
        var androidLogs: [String: String] = [:]
        func save() {
            let collected = androidLogs, statuses = notes
            DispatchQueue.global(qos: .utility).async {
                let result = Result { try write(to: destination, paths: paths, devices: devices, version: version, includeAndroidLog: includeAndroidLog, androidLogs: collected, androidLogNotes: statuses) }
                DispatchQueue.main.async {
                    switch result {
                    case .success:
                        if includeAndroidLog && statuses.values.contains("unavailable") {
                            model.showToast(model.text("报告已保存；部分 Android 日志未能读取，详情见报告。", "Report saved; some Android logs could not be collected. See the report."))
                        } else { model.showToast(model.text("诊断报告已保存。", "Diagnostic report saved.")) }
                    case .failure(let error): model.showError(error)
                    }
                }
            }
        }
        func collect(_ index: Int) {
            guard index < running.count else { save(); return }
            let device = running[index]
            model.call("logcat.dump", ["device": device.id, "lines": 2000]) { result in
                switch result {
                case .success(let value):
                    if let text = (value as? [String: Any])?["text"] as? String {
                        androidLogs[device.id] = String(decoding: text.utf8.suffix(2_097_152), as: UTF8.self)
                        notes[device.id] = "collected"
                    } else { notes[device.id] = "unavailable" }
                case .failure: notes[device.id] = "unavailable"
                }
                collect(index + 1)
            }
        }
        if includeAndroidLog { collect(0) } else { save() }
    }

    static func write(to destination: URL, paths: CenterPaths, devices: [DeviceInfo], version: String, includeAndroidLog: Bool,
                      androidLogs: [String: String] = [:], androidLogNotes: [String: String] = [:]) throws {
                let files = FileManager.default
                let temporary = files.temporaryDirectory.appendingPathComponent("miko-diagnostics-\(UUID().uuidString)", isDirectory: true)
                let folder = temporary.appendingPathComponent("miko-diagnostics", isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? files.removeItem(at: temporary) }
                let facts: [String: Any] = ["version": version, "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
                    "devices": devices.map { device -> [String: Any] in
                        var info: [String: Any] = ["name": device.name, "state": device.state, "android_api": device.api]
                        if includeAndroidLog { info["android_log"] = androidLogNotes[device.id] ?? "unavailable" }
                        return info
                    }]
                let data = try JSONSerialization.data(withJSONObject: facts, options: [.prettyPrinted, .sortedKeys])
                try redact(String(decoding: data, as: UTF8.self)).write(to: folder.appendingPathComponent("report.json"), atomically: true, encoding: .utf8)
                func copyLog(_ source: URL, name: String) throws {
                    guard files.fileExists(atPath: source.path) else { return }
                    let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
                    let end = try input.seekToEnd()
                    try input.seek(toOffset: end > 2_097_152 ? end - 2_097_152 : 0)
                    let text = String(decoding: try input.readToEnd() ?? Data(), as: UTF8.self)
                    try redact(text).write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
                }
                try copyLog(URL(fileURLWithPath: paths.logs).appendingPathComponent("daemon.log"), name: "daemon.log")
                for (index, device) in devices.enumerated() {
                    let dir = URL(fileURLWithPath: paths.data).appendingPathComponent("avo/devices").appendingPathComponent(device.id)
                    try copyLog(dir.appendingPathComponent("vmm.log"), name: "device-\(index + 1)-vmm.log")
                    try copyLog(dir.appendingPathComponent("kernel.log"), name: "device-\(index + 1)-kernel.log")
                    if includeAndroidLog, let log = androidLogs[device.id] {
                        try redact(log).write(to: folder.appendingPathComponent("device-\(index + 1)-logcat.log"), atomically: true, encoding: .utf8)
                    }
                }
                let zip = temporary.appendingPathComponent("report.zip")
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, zip.path]
                try process.run(); process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
                try Data(contentsOf: zip).write(to: destination, options: .atomic)
    }

    private static func redact(_ source: String) -> String {
        var text = source.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        let user = NSUserName()
        if user.count >= 3 { text = text.replacingOccurrences(of: user, with: "<user>") }
        let rules: [(String, String)] = [
            (#"(Account ?\{name=)[^,}]+"#, "$1<account>"),
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
            (#"(?i)\b(bearer|oauth2?:?)\s+[A-Za-z0-9._~+/=-]{8,}"#, "$1 <redacted>"),
            (#"(?i)\b([a-z_]*(?:token|password|passwd|secret|cookie|authorization|api[_-]?key|android[_ ]?id|imei|imsi)[a-z_]*)([\"']?\s*[:=]\s*[\"']?)[^\s\"',;&}]+"#, "$1$2<redacted>"),
            (#"\blocation -?\d+\.\d+ -?\d+\.\d+[^\n]*"#, "location <redacted>"),
            (#"(Location\[\w+) -?\d+\.\d+, ?-?\d+\.\d+"#, "$1 <redacted>"),
            (#"(https?://[^\s?\"'<>]+)\?[^\s\"'<>]+"#, "$1?<redacted>")
        ]
        for (pattern, replacement) in rules {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
            }
        }
        return text
    }
}
