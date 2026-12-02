// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import CryptoKit
import MediaPlayer
import UserNotifications

final class AvoMacBridge: NSObject, UNUserNotificationCenterDelegate {
    private weak var model: CenterModel?
    private var notifications: UNUserNotificationCenter?
    private var requestingPermission = false
    private var pendingAuthorization: [String: UNNotificationRequest] = [:]
    private var categories: [String: UNNotificationCategory] = [:]
    private var active: [String: [String: String]] = [:]
    private var media: [String: (boot: String, value: [String: Any])] = [:]
    private var mediaDevice: String?
    private var mediaTargets: [(MPRemoteCommand, Any)] = []
    private var diskFullDevices = Set<String>()

    init(model: CenterModel) { self.model = model }

    func install() {
        guard MikoApplicationIdentity.isHost(Bundle.main.bundleIdentifier) else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        notifications = center
    }

    func updateDiskFullDevices(_ devices: [Device]) {
        let full = Set(devices.filter { $0.running && $0.disk_full == true }.map(\.id))
        let cleared = diskFullDevices.subtracting(full)
        let added = full.subtracting(diskFullDevices)
        diskFullDevices = full
        guard let notifications else { return }
        for device in cleared {
            notifications.removePendingNotificationRequests(withIdentifiers: ["miko.disk-full.\(device)"])
            notifications.removeDeliveredNotifications(withIdentifiers: ["miko.disk-full.\(device)"])
        }
        for device in added {
            guard let item = devices.first(where: { $0.id == device }), let model else { continue }
            let content = UNMutableNotificationContent()
            content.title = model.text("设备所在磁盘空间不足", "Device storage disk is full")
            content.body = model.text("\(item.name) 的写入正在等待。请释放设备存储所在磁盘的空间。", "Writes for \(item.name) are waiting. Free space on the disk containing the device.")
            content.userInfo = ["device": device, "disk_full": true]
            let request = UNNotificationRequest(identifier: "miko.disk-full.\(device)", content: content, trigger: nil)
            notifications.getNotificationSettings { [weak self] settings in
                DispatchQueue.main.async {
                    guard self?.diskFullDevices.contains(device) == true,
                          settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
                    notifications.add(request)
                }
            }
        }
    }

    func receive(_ topic: String, data: [String: Any]) {
        guard let device = data["device"] as? String,
              let boot = data["boot_id"] as? String,
              let payload = data["payload"] as? [String: Any] else { return }
        switch topic {
        case "device.media":
            let previous = media[device]?.value["playing"] as? Bool == true
            if let value = payload["media"] as? [String: Any] {
                media[device] = (boot, value)
                if mediaDevice == nil || ((value["playing"] as? Bool == true) && !previous) { mediaDevice = device }
            } else {
                media.removeValue(forKey: device)
                if mediaDevice == device { mediaDevice = nil }
            }
            updateMedia()
        case "device.notification.posted":
            guard let value = payload["notification"] as? [String: Any],
                  let key = value["key"] as? String, let package = value["package"] as? String else { return }
            let id = "\(boot):\(key)"
            active[device, default: [:]][id] = package
            updateBadge(device: device, package: package)
            let content = UNMutableNotificationContent()
            content.title = (value["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? package
            content.body = value["body"] as? String ?? ""
            content.subtitle = model?.devices.first(where: { $0.id == device })?.name ?? device
            content.threadIdentifier = "\(device):\(package)"
            content.userInfo = ["device": device, "package": package, "boot": boot, "key": key]
            content.categoryIdentifier = category(for: value["actions"] as? [[String: Any]] ?? [])
            post(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        case "device.notification.removed":
            guard let key = payload["key"] as? String else { return }
            let id = "\(boot):\(key)"
            if let package = active[device]?.removeValue(forKey: id) { updateBadge(device: device, package: package) }
            pendingAuthorization.removeValue(forKey: id)
            notifications?.removePendingNotificationRequests(withIdentifiers: [id])
            notifications?.removeDeliveredNotifications(withIdentifiers: [id])
        case "device.web_link":
            if let text = payload["url"] as? String, let url = Self.webURL(text) { NSWorkspace.shared.open(url) }
        default: break
        }
    }

    func count(device: String, package: String) -> Int {
        active[device]?.values.filter { $0 == package }.count ?? 0
    }

    func retainRunningDevices(_ devices: Set<String>) {
        for device in Array(active.keys) where !devices.contains(device) {
            active.removeValue(forKey: device)
        }
        pendingAuthorization = pendingAuthorization.filter {
            guard let device = $0.value.content.userInfo["device"] as? String else { return false }
            return devices.contains(device)
        }
        media = media.filter { devices.contains($0.key) }
        if let current = mediaDevice, media[current] == nil { mediaDevice = nil; updateMedia() }
    }

    private func updateMedia() {
        if let current = mediaDevice, media[current]?.value["playing"] as? Bool != true,
           let playing = media.keys.sorted().first(where: { media[$0]?.value["playing"] as? Bool == true }) {
            mediaDevice = playing
        }
        if mediaDevice == nil { mediaDevice = media.first(where: { $0.value.value["playing"] as? Bool == true })?.key ?? media.keys.sorted().first }
        guard let device = mediaDevice, let session = media[device] else {
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            for (command, target) in mediaTargets { command.removeTarget(target); command.isEnabled = false }
            mediaTargets.removeAll()
            return
        }
        if mediaTargets.isEmpty { registerMediaCommands() }
        let value = session.value
        let playing = value["playing"] as? Bool == true
        let title = value["title"] as? String ?? ""
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? (value["package"] as? String ?? device) : title,
            MPMediaItemPropertyArtist: value["artist"] as? String ?? "",
            MPMediaItemPropertyAlbumTitle: value["album"] as? String ?? "",
            MPMediaItemPropertyPlaybackDuration: (value["durationMs"] as? Double ?? 0) / 1000,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: (value["positionMs"] as? Double ?? 0) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? (value["speed"] as? Double ?? 1) : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let encoded = value["artwork"] as? String, let data = Data(base64Encoded: encoded), let image = NSImage(data: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = value["next"] as? Bool == true
        commands.previousTrackCommand.isEnabled = value["previous"] as? Bool == true
        commands.changePlaybackPositionCommand.isEnabled = value["seek"] as? Bool == true
    }

    private func registerMediaCommands() {
        let commands = MPRemoteCommandCenter.shared()
        let simple: [(MPRemoteCommand, String)] = [
            (commands.playCommand, "play"), (commands.pauseCommand, "pause"),
            (commands.togglePlayPauseCommand, "toggle"), (commands.nextTrackCommand, "next"),
            (commands.previousTrackCommand, "previous"), (commands.stopCommand, "stop")
        ]
        for (command, action) in simple {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                DispatchQueue.main.async { self?.sendMedia(action) }
                return .success
            }
            mediaTargets.append((command, target))
        }
        let seek = commands.changePlaybackPositionCommand
        let target = seek.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = max(0, event.positionTime * 1000)
            DispatchQueue.main.async { self?.sendMedia("seek", position: position) }
            return .success
        }
        mediaTargets.append((seek, target))
    }

    private func sendMedia(_ command: String, position: Double = 0) {
        guard let device = mediaDevice, let session = media[device] else { return }
        model?.call("media.control", ["device": device, "boot_id": session.boot, "command": command, "position_ms": Int64(position)]) { result in
            if case .failure(let error) = result { NSLog("miko media: %@", String(describing: error)) }
        }
    }

    private func updateBadge(device: String, package: String) {
        model?.avoAppWindows.setBadge(device: device, package: package, count: count(device: device, package: package))
    }

    private func category(for actions: [[String: Any]]) -> String {
        guard !actions.isEmpty, let notifications else { return "" }
        let data = (try? JSONSerialization.data(withJSONObject: actions, options: [.sortedKeys])) ?? Data()
        let identifier = "miko." + SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        if categories[identifier] == nil {
            if categories.count >= 64 { categories.removeAll() }
            let buttons: [UNNotificationAction] = actions.compactMap { action in
                guard let index = action["index"] as? Int, let title = action["title"] as? String else { return nil }
                let id = "action.\(index)"
                if action["reply"] as? Bool == true {
                    return UNTextInputNotificationAction(identifier: id, title: title, options: [],
                        textInputButtonTitle: model?.text("发送", "Send") ?? "Send",
                        textInputPlaceholder: action["hint"] as? String ?? "")
                }
                return UNNotificationAction(identifier: id, title: title)
            }
            categories[identifier] = UNNotificationCategory(identifier: identifier, actions: buttons, intentIdentifiers: [], options: [])
            notifications.setNotificationCategories(Set(categories.values))
        }
        return identifier
    }

    private func post(_ request: UNNotificationRequest) {
        guard let notifications else { return }
        notifications.getNotificationCategories { [weak self] _ in
            self?.postAfterCategories(request, center: notifications)
        }
    }

    private func postAfterCategories(_ request: UNNotificationRequest, center notifications: UNUserNotificationCenter) {
        notifications.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let device = request.content.userInfo["device"] as? String,
                      self.active[device]?[request.identifier] != nil else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    notifications.add(request) { error in
                        if let error { NSLog("miko notification: %@", error.localizedDescription) }
                    }
                case .notDetermined:
                    self.pendingAuthorization[request.identifier] = request
                    guard !self.requestingPermission else { return }
                    self.requestingPermission = true
                    notifications.requestAuthorization(options: [.alert]) { granted, error in
                        DispatchQueue.main.async {
                            self.requestingPermission = false
                            let pending = self.pendingAuthorization.values
                            self.pendingAuthorization.removeAll()
                            if granted {
                                for request in pending { notifications.add(request) }
                            }
                            if let error { NSLog("miko notification permission: %@", error.localizedDescription) }
                        }
                    }
                default: break
                }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        DispatchQueue.main.async { [weak self] in
            defer { completion() }
            guard let model = self?.model, let device = info["device"] as? String else { return }
            if info["disk_full"] as? Bool == true {
                (NSApp.delegate as? CenterWindowPresenting)?.showCenterWindow()
                return
            }
            if response.actionIdentifier.hasPrefix("action."),
               let index = Int(response.actionIdentifier.dropFirst("action.".count)),
               let boot = info["boot"] as? String, let key = info["key"] as? String {
                let text = (response as? UNTextInputNotificationResponse)?.userText
                model.call("notification.action", ["device": device, "boot_id": boot, "key": key,
                                                   "index": index, "text": text as Any? ?? NSNull()]) { result in
                    if case .failure(let error) = result { model.showError(error) }
                }
                return
            }
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            if let package = info["package"] as? String, model.avoAppWindows.focus(device: device, package: package) { return }
            if let package = info["package"] as? String,
               let app = model.lastInstalledApps[device]?.first(where: { $0.package == package }) {
                model.openSeparateAppWindow(app, device: device)
            }
        }
    }

    // Avo GuestLinkPolicy limits the host to web URLs and keeps guest-local
    // addresses from being resolved as the Mac's services.
    private static func webURL(_ text: String) -> URL? {
        guard text.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7f }),
              let url = URL(string: text),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              !isLoopback(host) else { return nil }
        return url
    }

    private static func isLoopback(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        while name.hasSuffix(".") { name.removeLast() }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        func loopback(_ address: UInt32) -> Bool { address == 0 || address >> 24 == 127 }
        var v4 = in_addr()
        if inet_aton(name, &v4) == 1 { return loopback(UInt32(bigEndian: v4.s_addr)) }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, name, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes.dropLast().allSatisfy({ $0 == 0 }) { return bytes[15] <= 1 }
        if bytes[..<10].allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
            return loopback(bytes[12...].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        }
        return false
    }
}
