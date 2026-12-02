// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

extension CenterModel {
    var usesCenterFixture: Bool { ProcessInfo.processInfo.environment["MIKO_CENTER_FIXTURE"] != nil }

    func callAvoCenter(_ method: String, _ params: [String: Any],
                       progress: CenterRequestTracker.Progress?, done: @escaping CenterRequestTracker.Completion) -> Bool {
        func send(_ command: String, _ values: [String: Any] = [:],
                  map: @escaping (Any) -> Any = { $0 }) {
            sendCenterRequest(command, values, onProgress: progress, readTimeout: nil) { done($0.map(map)) }
        }
        func unavailable() {
            done(.failure(CenterMessageError(message: text("此功能暂未接入 Avo。", "This feature is not available with Avo yet."))))
        }
        if usesCenterFixture { return false }
        switch method {
        case "device.list":
            send(method) { value in
                (value as? [[String: Any]] ?? []).map(Self.avoDevice)
            }
        case "device.details":
            send(method, params) { value in
                guard let item = value as? [String: Any] else { return value }
                let hardware = item["hardware"] as? [String: Any] ?? [:]
                return ["device": Self.avoDevice(item), "config": [
                    "hw.cpu.ncore": String(hardware["cpus"] as? Int ?? 4),
                    "hw.ramSize": String(hardware["memory_mib"] as? Int ?? 3072),
                    "hw.lcd.width": String(hardware["width"] as? Int ?? 720),
                    "hw.lcd.height": String(hardware["height"] as? Int ?? 1280),
                    "hw.lcd.density": String(hardware["density"] as? Int ?? 320),
                ], "data_mib": hardware["data_mib"] ?? NSNull(), "audio_enabled": hardware["audio_enabled"] ?? true, "sync_mac_environment": item["sync_mac_environment"] ?? false,
                    "root_enabled": item["root_enabled"] ?? false,
                    "host_web_links": item["host_web_links"] ?? false,
                    "disk_usage": item["disk_usage"] ?? NSNull(),
                    "storage": item["storage"] ?? NSNull(), "shared_dir": item["shared_dir"] ?? NSNull(),
                    "shared_guest_path": item["shared_guest_path"] ?? NSNull(), "shared_mount": item["shared_mount"] ?? NSNull()]
            }
        case "device.create":
            guard let title = params["name"] as? String, let image = params["image"] as? String,
                  let adb = avoAdb(), let runtime = avoRuntime() else {
                done(.failure(CenterMessageError(message: text("请选择已安装的 Avo.app、ADB 和 Cuttlefish 镜像。", "Select an installed Avo.app, ADB and Cuttlefish image."))))
                return true
            }
            let profile = params["profile"] as? String ?? "cuttlefish"
            let size = Self.avoProfiles.first { $0.0 == profile } ?? Self.avoProfiles[0]
            let hardware: [String: Any] = [
                "cpus": params["cpus"] ?? 4, "memory_mib": params["ram_mb"] ?? 3072,
                "width": params["width"] ?? size.2, "height": params["height"] ?? size.3,
                "density": params["density"] ?? 320,
                "data_mib": params["data_mb"] ?? 8192,
                "audio_enabled": params["audio"] ?? true,
                "profile": profile,
            ]
            send("device.create", ["device": Self.avoID(title), "display_name": title, "image_dir": image,
                                   "adb_path": adb, "runtime_app": runtime, "hardware": hardware,
                                   "root_enabled": params["root_mode"] as? String == "magisk",
                                   "shell_root": params["root_mode"] as? String == "adb"]) { value in
                (value as? [String: Any]).map(Self.avoDevice) ?? value
            }
        case "device.clone_task", "device.clone":
            guard let name = params["name"] as? String, let device = params["device"] else { return false }
            send("device.clone", ["device": device, "name": Self.avoID(name), "display_name": name]) { value in
                (value as? [String: Any]).map(Self.avoDevice) ?? value
            }
        case "device.stop_task":
            send("device.stop", params.filter { $0.key == "device" })
        case "file.install_task":
            send("file.install", params)
        case "device.start", "device.restart":
            send(method, params.filter { $0.key == "device" })
        case "app.copy_install":
            send(method, params)
        case "profile.list":
            done(.success(Self.avoProfiles.map { profile -> [String: Any] in
                ["id": profile.0, "name": profile.1, "width": profile.2, "height": profile.3,
                 "ram_mb": 3072, "cpus": 4, "data_mb": 8192, "audio": true,
                 "form_factor": profile.0 == "pixel_tablet" ? "tablet" : "phone"]
            }))
        case "image.list":
            if params["available"] as? Bool == true { done(.success([] as [Any])) }
            else {
                send("image.list") { value in
                    (value as? [[String: Any]] ?? []).compactMap { item -> [String: Any]? in
                        guard let path = item["path"] as? String else { return nil }
                        return ["api": item["api"] as? Int ?? 0, "tag": "cuttlefish", "abi": "arm64-v8a", "installed_in": path, "avo_path": path]
                    }
                }
            }
        case "image.inventory":
            send("image.inventory") { value in
                (value as? [[String: Any]] ?? []).compactMap { item -> [String: Any]? in
                    guard let path = item["path"] as? String else { return nil }
                    let managed = item["managed"] as? Bool == true
                    let users = item["used_by"] as? [[String: Any]] ?? []
                    return ["api": item["api"] as? Int ?? 0, "tag": "cuttlefish", "abi": "arm64-v8a",
                            "package": path, "source": managed ? "managed" : "external", "root": path,
                            "can_delete": managed && users.isEmpty, "used_by": users]
                }
            }
        case "sdk.status":
            var result: [String: Any] = ["runtime_needs_install": avoRuntime() == nil]
            if let adb = avoAdb() {
                result["tools_sdk"] = URL(fileURLWithPath: adb).deletingLastPathComponent().deletingLastPathComponent().path
            }
            done(.success(result))
        case "settings.get":
            done(.success(["default_root_mode": "none", "budget_percent": 80] as [String: Any]))
        case "sync.status", "sync.start", "sync.stop", "sync.set_leader", "sync.set_options", "sync.add_follower", "sync.remove_follower", "sync.display", "sync.set_display", "sync.report":
            routeAvoSync(method, params, done: done)
        case "center.paths", "center.about", "center.prefs.get", "center.prefs.set", "center.quit", "center.storage.estimate", "center.storage.migrate", "cache.list", "cache.prune",
             "device.stop", "device.edit", "device.reset", "device.delete", "device.connect_info", "app.list", "app.inspect", "app.launch", "app.uninstall",
             "image.remove", "image.offer", "image.install", "file.install", "file.push", "file.pull", "file.sync.start", "file.sync.stop", "file.sync.list", "file.sync.resolve", "logcat.dump", "logcat.clear", "logcat.follow",
             "media.screenshot", "clipboard.get", "clipboard.set", "flow.validate", "flow.run", "flow.status", "flow.control",
             "host.budget", "memory_budget.get", "memory_budget.set", "root.status", "root.set", "root.verify", "root.system_write", "root.auto_grant", "root.module.install", "root.cacert.install", "root.cacert.list", "root.cacert.verify", "root.cacert.remove", "device.props.get", "device.props.set", "phone.gsm", "phone.sms", "phone.call", "identity.get", "identity.set", "gps.get", "gps.set", "gps.reset", "camera.get", "camera.set", "microphone.get", "microphone.set", "audio.output.get", "audio.output.set", "system.activity", "widget.list", "widget.open", "widget.close", "dev.get", "dev.set",
             "battery.get", "battery.set", "battery.reset", "sensor.shake", "sensor.get", "sensor.set", "sensor.reset", "audio.inject", "audio.stop", "fingerprint.enable", "fingerprint.touch", "notification.action", "media.control", "auto_pause.get", "auto_pause.set",
             "gps.route", "gps.route_status", "gps.route_control", "gps.route_stop",
             "network.get", "network.set", "network.shaping.get", "network.shaping.set",
             "network.proxy.get", "network.proxy.set", "network.proxy.clear",
             "script.list", "script.rename", "script.delete", "script.import", "script.export", "script.actions", "script.edit", "script.play", "script.play_control",
             "jobs.list", "jobs.get", "jobs.wait", "jobs.cancel", "daemon.status", "commands.list":
            return false
        default:
            if method.hasPrefix("avo.") || method == "image.add" { return false }
            unavailable()
        }
        return true
    }

    private static let avoProfiles = [
        ("cuttlefish", "Cuttlefish", 720, 1280),
        ("pixel7", "Pixel 7", 1080, 1920),
        ("pixel_tablet", "Pixel Tablet", 1600, 1000),
    ]

    private static func avoDevice(_ item: [String: Any]) -> [String: Any] {
        let id = item["device"] as? String ?? ""
        let image = item["image_dir"] as? String ?? ""
        let hardware = item["hardware"] as? [String: Any]
        let runtime: Any = (item["adb_serial"] as? String).map { ["adb_serial": $0] as Any } ?? NSNull()
        let running = item["running"] as? Bool == true
        let mode = item["root_mode"] as? String ?? (item["root_enabled"] as? Bool == true ? "magisk" : "none")
        let root = ["mode": mode, "health": running && mode != "none" ? "ok" : "unverified"]
        return ["id": id, "boot_id": item["boot_id"] ?? NSNull(), "name": item["display_name"] as? String ?? id,
                "profile": hardware?["profile"] as? String ?? "cuttlefish", "sdk_root": item["runtime_app"] as? String ?? "",
                "root": root, "launch": [:],
                "runtime": runtime, "paused": item["paused"] as? Bool ?? false,
                "disk_full": item["disk_full"] as? Bool ?? false,
                "status": ["state": running ? "running" : (item["starting"] as? Bool == true ? "starting" : "stopped")],
                "image": ["api": item["api"] as? Int ?? 0, "tag": "cuttlefish", "path": image]]
    }

    private static func avoID(_ title: String) -> String {
        let name = title.lowercased().map { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "-" || char == "_") ? char : "-"
        }
        let slug = String(name.prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if title.unicodeScalars.allSatisfy(\.isASCII), !slug.isEmpty { return slug }
        return "device-" + UUID().uuidString.prefix(8).lowercased()
    }

    func avoRuntime() -> String? {
        let bundle = Bundle.main.bundleURL
        let appDirectory = bundle.deletingLastPathComponent()
        let files = FileManager.default
        return [bundle.path, ProcessInfo.processInfo.environment["MIKO_AVO_RUNTIME_APP"],
                appDirectory.appendingPathComponent("Avo.app").path,
                "/Volumes/External/Applications/Avo.app", "/Applications/Avo.app"].compactMap { $0 }
            .first { path in
                files.fileExists(atPath: path + "/Contents/Resources/gfxstream/lib64/libgfxstream_backend.dylib")
                    && (files.isExecutableFile(atPath: path + "/Contents/Helpers/avo-vmm")
                        || files.isExecutableFile(atPath: path + "/Contents/MacOS/avo-vmm"))
            }
    }

    func avoAdb() -> String? {
        let env = ProcessInfo.processInfo.environment
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/adb").path
        return [bundled, env["MIKO_AVO_ADB"], env["ANDROID_HOME"].map { $0 + "/platform-tools/adb" },
                env["ANDROID_SDK_ROOT"].map { $0 + "/platform-tools/adb" },
                "/Volumes/External/SDK/android-sdk/platform-tools/adb",
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk/platform-tools/adb").path,
                "/opt/homebrew/bin/adb", "/usr/local/bin/adb"].compactMap { $0 }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func chooseAvoImage(_ completion: @escaping (Bool) -> Void) {
        let panel = NSOpenPanel()
        panel.message = text("选择已解包的 Cuttlefish arm64 镜像目录", "Select an unpacked Cuttlefish arm64 image")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runOwnedModal() == .OK, let url = panel.url else { completion(false); return }
        call("image.add", ["image_dir": url.path]) { [weak self] result in
            if case .failure(let error) = result { self?.showError(error.localizedDescription); completion(false) }
            else { completion(true) }
        }
    }
}

final class AvoClipboard {
    private weak var model: CenterModel?
    private let pasteboard = NSPasteboard.general
    private var timer: Timer?
    private var changeCount: Int?
    private var syncing = false

    init(model: CenterModel) { self.model = model }

    func setRunning(_ running: Bool) {
        if !running {
            timer?.invalidate()
            timer = nil
            changeCount = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            poll(initialize: true)
        }
    }

    private func poll(initialize: Bool = false) {
        guard !syncing, changeCount != pasteboard.changeCount else { return }
        changeCount = pasteboard.changeCount
        guard let text = pasteboard.string(forType: .string) else { return }
        syncing = true
        model?.call("avo.clipboard_sync", ["text": text, "initialize": initialize]) { [weak self] _ in self?.syncing = false }
    }

    func receive(_ topic: String, data: [String: Any]) {
        guard let model, let boot = data["boot_id"] as? String else { return }
        if topic == "device.clipboard.ready" {
            if let text = pasteboard.string(forType: .string) {
                model.call("avo.clipboard_sync", ["text": text, "only_boot_id": boot, "initialize": true]) { _ in }
            }
            return
        }
        guard let device = data["device"] as? String, changeCount == pasteboard.changeCount else { return }
        let before = pasteboard.changeCount
        model.call("clipboard.get", ["device": device]) { [weak self] result in
            guard let self, before == self.pasteboard.changeCount,
                  let reply = try? result.get() as? [String: Any], reply["boot_id"] as? String == boot,
                  let text = reply["text"] as? String, text != self.pasteboard.string(forType: .string) else { return }
            self.pasteboard.clearContents()
            self.pasteboard.setString(text, forType: .string)
            self.changeCount = self.pasteboard.changeCount
            self.model?.call("avo.clipboard_sync", ["text": text, "except_boot_id": boot]) { _ in }
        }
    }
}
