// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import GameController
import MetalKit

struct AvoPlayerConnection: Decodable {
    struct Frame: Decodable { let shm_name: String }
    let device: String
    let boot_id: String
    let frame: Frame?
    let rotation: UInt32?
    let audio_tap: AvoAudioTap?
}

final class AvoPlayerSession {
    private weak var model: CenterModel?
    private weak var transport: PlayerTransport?
    private let name: String
    private let nativeSize: (width: Int, height: Int)
    let video: AvoPlayerView
    var onGeometry: ((NSSize, Int) -> Void)? {
        didSet { if let size { onGeometry?(size, Int(rotation)) } }
    }
    private var size: NSSize?
    private var rotation: UInt32 = 0
    private var boot: String?
    private var audioTap: AvoAudioTap?
    private var poll: Timer?
    private var refreshPending = false
    private var gamepadTimer: Timer?
    private var lastPad: [Int]?
    private var padButtons = Set<String>()
    private var padAxes: [String: Double] = [:]
    private var mappedPad = false
    private var selectedPad: GCController?
    private var automaticPad = true
    private var playbackID: String?
    private var playbackJob: String?
    private var playbackCancelled = false
    private var pending: [([String: Any], Int?)] = []
    private var sending = false
    private var held = Set<Int>()

    init(model: CenterModel, transport: PlayerTransport, name: String, width: Int, height: Int) throws {
        guard let metal = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
        self.model = model
        self.transport = transport
        self.name = name
        nativeSize = (width, height)
        video = try AvoPlayerView(renderingWith: metal)
        video.isHidden = true
        video.onFirstFrame = { [weak transport] in transport?.avoPresentedFrame() }
        video.onDisplaySize = { [weak self] size in
            guard let self else { return }
            self.size = size
            self.onGeometry?(size, Int(self.rotation))
            self.transport?.avoFrameSize(size)
        }
    }

    var isActive: Bool { poll != nil }

    func start() {
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
        gamepadTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.sampleGamepad() }
    }

    func stop() {
        poll?.invalidate()
        poll = nil
        gamepadTimer?.invalidate()
        gamepadTimer = nil
        release()
        if !pending.isEmpty, let boot {
            model?.call("avo.input", ["boot_id": boot, "event": ["type": "release"]]) { _ in }
            pending.removeAll()
        }
        boot = nil
        audioTap = nil
        video.useFrame(named: nil, rotation: 0)
        video.isHidden = true
    }

    deinit { poll?.invalidate(); gamepadTimer?.invalidate() }

    private func refresh() {
        guard !refreshPending, let model else { return }
        refreshPending = true
        model.call("avo.status", ["device": name]) { [weak self, weak model] result in
            guard let self, let model else { return }
            self.refreshPending = false
            guard self.isActive, let value = try? result.get() else { return }
            if value is NSNull { self.video.finishRecording(); return }
            guard let info = try? model.decode(value, as: AvoPlayerConnection.self) else { return }
            if self.boot != info.boot_id {
                self.video.finishRecording()
                self.boot = nil
                self.release()
                self.boot = info.boot_id
                if let transport = self.transport, transport.windowQuality != 1 {
                    self.setWindowQuality(transport.windowQuality, persist: false)
                }
            }
            self.audioTap = info.audio_tap
            let rotation = info.rotation ?? 0
            if rotation != self.rotation { self.release(); self.rotation = rotation }
            self.video.isHidden = info.frame == nil
            self.video.useFrame(named: info.frame?.shm_name, rotation: rotation)
        }
    }

    func setWindowQuality(_ value: UInt8, persist: Bool = true) {
        guard let boot, let model, let transport, !transport.windowQualityPending else { return }
        let scale = max(320 / Double(min(nativeSize.width, nativeSize.height)),
                        value == 0 ? 0.8 : value == 2 ? 0.65 : 1)
        let width = max(320, Int((Double(nativeSize.width) * scale).rounded()))
        let height = max(320, Int((Double(nativeSize.height) * scale).rounded()))
        transport.windowQualityPending = true
        model.call("avo.resize", ["boot_id": boot, "width": width, "height": height]) { [weak self, weak transport, weak model] result in
            guard let transport else { return }
            transport.windowQualityPending = false
            guard self?.boot == boot, let model, let self else { return }
            switch result {
            case .success(let response):
                transport.windowQuality = value
                do {
                    if persist, let directory = model.dataDirectory {
                        try WindowQualityStore(dataDirectory: directory, device: self.name, avo: true).save(value)
                    }
                    if persist {
                        let logical = (response as? [String: Any])?["native"] as? Bool == false
                        let size = "\(width) × \(height)"
                        transport.onStatus?(logical ? model.text("逻辑分辨率 \(size)", "Logical resolution \(size)") : size)
                    }
                } catch { transport.onStatus?(error.localizedDescription) }
                self.refresh()
            case .failure(let error):
                transport.onStatus?(error.localizedDescription)
            }
        }
    }

    func receive(_ message: [String: Any]) {
        guard let command = message["type"] as? String, let model, let transport else { return }
        switch command {
        case "touch", "mapped_touch":
            guard !transport.syncFollowerLocked, let x = message["x"] as? Double, let y = message["y"] as? Double,
                  let down = message["down"] as? Bool else { return }
            let id = message["id"] as? Int ?? 1
            let move = down && !held.insert(id).inserted ? id : nil
            if !down { held.remove(id) }
            let point: (Double, Double)
            switch rotation {
            case 1: point = (1 - y, x)
            case 2: point = (1 - x, 1 - y)
            case 3: point = (y, 1 - x)
            default: point = (x, y)
            }
            func axis(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 32767).rounded()) }
            enqueue(["type": "touch", "id": id, "x": axis(point.0), "y": axis(point.1), "down": down], move: move)
        case "key", "tool_key":
            guard !transport.syncFollowerLocked, let key = message["key"] as? String else { return }
            let named = ["back": "Back", "home": "Home", "recents": "AppSwitch", "power": "Power",
                         "volume_up": "Volume_Up", "volume_down": "Volume_Down"][key] ?? key
            for down in (message["down"] as? Bool).map({ [$0] }) ?? [true, false] {
                enqueue(["type": "named_key", "key": named, "down": down])
            }
        case "editing_shortcut":
            guard !transport.syncFollowerLocked, let key = message["key"] as? String else { return }
            var event: [String: Any] = ["type": "editing_shortcut", "key": key]
            if let text = message["text"] as? String { event["text"] = text }
            enqueue(event)
        case "text", "paste":
            if !transport.syncFollowerLocked, let text = message["text"] as? String { enqueue(["type": "text", "text": text]) }
        case "release", "sync_release":
            release()
        case "mapping_hold", "sync_mode", "sync_input", "native_gamepad_leader":
            break
        case "rotate":
            guard let boot else { return }
            release()
            model.call("avo.rotate", ["boot_id": boot, "direction": message["direction"] as? Int ?? 1]) { [weak self] result in
                if case .failure(let error) = result { self?.transport?.onStatus?(error.localizedDescription) }
                else { self?.refresh() }
            }
        case "screenshot":
            if let path = message["path"] { perform("media.screenshot", ["path": path], success: model.text("截图已保存", "Screenshot saved")) }
        case "install", "send_file", "push":
            if let path = message["path"] as? String {
                let install = PlayerDrop.isPackage(URL(fileURLWithPath: path))
                perform(install ? "file.install" : "file.push", [install ? "apk" : "local": path],
                        success: install ? model.text("应用已安装", "App installed") : model.text("文件已发送", "File sent"))
            }
        case "script_record_start":
            guard let boot, transport.frameWidth > 0, transport.frameHeight > 0 else { return }
            model.call("avo.record_start", ["boot_id": boot, "width": transport.frameWidth, "height": transport.frameHeight]) { [weak self] result in
                self?.scriptResult(result, op: "record", state: "recording")
            }
        case "script_record_stop":
            guard let boot, let title = message["name"] else { return }
            model.call("avo.record_stop", ["boot_id": boot, "name": title]) { [weak self] result in
                self?.scriptResult(result, op: "record", state: "saved")
            }
        case "script_record_pause", "script_record_resume", "script_record_cancel":
            guard let boot else { return }
            let action = String(command.dropFirst("script_record_".count))
            model.call("avo.record_control", ["boot_id": boot, "command": action]) { [weak self] result in
                switch result {
                case .success(let value): self?.scriptResult(.success(value), op: "record", state: "")
                case .failure(let error): self?.scriptResult(.failure(error), op: "error", state: "")
                }
            }
        case "script_play_start", "script_play_default":
            guard let boot, let script = message["id"] as? String, playbackID == nil else { return }
            let id = UUID().uuidString.lowercased()
            var params: [String: Any] = ["boot_id": boot, "play_id": id, "id": script]
            params["options"] = message["options"]
            pending.removeAll()
            held.removeAll()
            playbackID = id
            playbackCancelled = false
            transport.applyScriptNotification(["op": "play", "state": "playing", "id": script, "count": 1])
            model.call("script.play", params, onProgress: { [weak self] _, job, _ in
                guard let self, self.playbackID == id, let job, self.playbackJob == nil else { return }
                self.playbackJob = job
                if self.playbackCancelled { self.cancelPlaybackJob() }
            }) { [weak self] result in
                guard let self, self.playbackID == id else { return }
                self.playbackID = nil
                self.playbackJob = nil
                if self.playbackCancelled { self.transport?.applyScriptNotification(["op": "play", "state": "stopped"]) }
                else { self.scriptResult(result, op: "play", state: "finished") }
                self.playbackCancelled = false
                self.sendNext()
            }
        case "script_play_pause", "script_play_resume":
            guard let boot, let playbackID, !playbackCancelled else { return }
            let action = String(command.dropFirst("script_play_".count))
            model.call("script.play_control", ["boot_id": boot, "play_id": playbackID, "command": action]) { [weak self] result in
                if case .failure(let error) = result { self?.scriptResult(.failure(error), op: "error", state: "") }
            }
        case "script_play_stop":
            stopPlayback()
        case "start_recording":
            guard let path = message["path"] as? String else { return }
            let includeAudio = message["audio"] as? Bool ?? false
            do {
                try video.startRecording(url: URL(fileURLWithPath: path), audio: includeAudio ? audioTap : nil) { [weak transport] result in
                    transport?.avoRecordingFinished(result, includeAudio: includeAudio)
                }
                transport.avoRecordingStarted()
            } catch {
                transport.avoRecordingFinished(.failure(error), includeAudio: includeAudio)
            }
        case "stop_recording":
            video.finishRecording()
        default:
            if receiveScriptLibrary(command, message) { return }
            let message = model.text("此功能暂未接入 Avo。", "This feature is not available with Avo yet.")
            if command.hasPrefix("script_") { transport.applyScriptNotification(["op": "error", "message": message]) }
            else { transport.onStatus?(message) }
        }
    }

    private func stopPlayback() {
        guard playbackID != nil, !playbackCancelled else { return }
        playbackCancelled = true
        cancelPlaybackJob()
    }

    private func cancelPlaybackJob() {
        if let playbackJob { model?.call("jobs.cancel", ["job": playbackJob]) { _ in } }
    }

    func receivePlayback(_ data: [String: Any]) {
        guard let playbackID, data["play_id"] as? String == playbackID,
              data["boot_id"] as? String == boot, !playbackCancelled else { return }
        transport?.applyScriptNotification(data)
    }

    private func receiveScriptLibrary(_ command: String, _ message: [String: Any]) -> Bool {
        let method: String
        var params = message
        params.removeValue(forKey: "type")
        switch command {
        case "script_list": method = "script.list"
        case "script_rename": method = "script.rename"
        case "script_delete": method = "script.delete"
        case "script_import": method = "script.import"
        case "script_export": method = "script.export"
        case "script_actions_get": method = "script.actions"
        case "script_action_delete", "script_action_wait", "script_action_move", "script_action_gesture", "script_action_call":
            method = "script.edit"
            let id = params.removeValue(forKey: "id")
            let revision = params.removeValue(forKey: "revision")
            params["type"] = String(command.dropFirst("script_action_".count))
            params = ["edit": params]
            params["id"] = id
            params["revision"] = revision
        default: return false
        }
        model?.call(method, params) { [weak self] result in
            guard let self, let transport = self.transport else { return }
            switch result {
            case .success(let value):
                switch method {
                case "script.list": transport.applyScriptNotification(["op": "list", "scripts": value])
                case "script.actions", "script.edit":
                    self.scriptResult(result, op: "actions", state: "")
                    if method == "script.edit" { NotificationCenter.default.post(name: .playerScriptsChanged, object: nil) }
                case "script.export":
                    transport.onStatus?(t("操作录制已导出", "Recording exported", transport.language))
                default:
                    NotificationCenter.default.post(name: .playerScriptsChanged, object: nil)
                }
            case .failure(let error): self.scriptResult(.failure(error), op: "error", state: "")
            }
        }
        return true
    }

    private func scriptResult(_ result: Result<Any, Error>, op: String, state: String) {
        switch result {
        case .success(let value):
            var notification = value as? [String: Any] ?? [:]
            notification["op"] = op
            if !state.isEmpty { notification["state"] = state }
            transport?.applyScriptNotification(notification)
        case .failure(let error):
            let details = error as? CenterMessageError
            if op == "play", details?.data?["cancelled"] as? Bool == true {
                transport?.applyScriptNotification(["op": op, "state": "stopped"])
            } else {
                var notification: [String: Any] = ["op": op, "state": "failed", "message": error.localizedDescription]
                notification["code"] = details?.code
                transport?.applyScriptNotification(notification)
            }
        }
    }

    private func perform(_ command: String, _ values: [String: Any], success: String) {
        var values = values
        values["device"] = name
        model?.call(command, values) { [weak transport] result in
            switch result {
            case .success: transport?.onStatus?(success)
            case .failure(let error): transport?.onStatus?(error.localizedDescription)
            }
        }
    }

    func release() {
        pending.removeAll()
        held.removeAll()
        lastPad = nil
        padButtons.removeAll()
        padAxes.removeAll()
        transport?.onGamepadReset?()
        if transport?.syncFollowerLocked != true { enqueue(["type": "release"]) }
    }

    private func enqueue(_ event: [String: Any], move: Int? = nil) {
        guard boot != nil else { return }
        if playbackID != nil && !playbackCancelled {
            guard event["type"] as? String != "release", event["down"] as? Bool != false else { return }
            stopPlayback()
        }
        if let move, pending.last?.1 == move { pending.removeLast() }
        pending.append((event, move))
        sendNext()
    }

    private func sendNext() {
        guard playbackID == nil, !sending, let boot, let model, !pending.isEmpty else { return }
        sending = true
        let (event, _) = pending.removeFirst()
        model.call("avo.input", ["boot_id": boot, "event": event]) { [weak self] result in
            guard let self else { return }
            self.sending = false
            if case .failure(let error) = result, event["type"] as? String != "release" {
                self.transport?.onStatus?(error.localizedDescription)
            }
            if case .success(let value) = result, let count = (value as? [String: Any])?["event_count"] as? Int,
               self.transport?.scriptRecording != .idle {
                self.transport?.applyScriptNotification(["op": "record", "event_count": count])
            }
            self.sendNext()
        }
    }

    func configureGamepadControls() {
        transport?.onRefreshGamepads = { [weak self] in self?.refreshGamepads() }
        transport?.onRefreshGamepadStatus = { [weak self] in self?.refreshGamepads() }
        transport?.onSelectGamepad = { [weak self] index in
            guard let self, let transport = self.transport, GCController.controllers().indices.contains(index) else { return }
            self.release()
            self.automaticPad = true
            self.selectedPad = GCController.controllers()[index]
            transport.gamepadState = .connected
            self.refreshGamepads()
        }
        transport?.onToggleGamepad = { [weak self] in
            guard let self else { return }
            if self.transport?.gamepadState == .connected { self.disconnectGamepad(disableAutomatic: true) }
            else if !GCController.controllers().isEmpty { self.transport?.onSelectGamepad?(0) }
        }
        transport?.onStopGamepad = { [weak self] in self?.disconnectGamepad(disableAutomatic: true) }
    }

    private func refreshGamepads() {
        guard let transport else { return }
        let controllers = GCController.controllers()
        if let selectedPad, !controllers.contains(where: { $0 === selectedPad }) { disconnectGamepad() }
        transport.gamepads = controllers.enumerated().map { index, pad in
            GamepadController(id: index, name: pad.vendorName ?? "Game Controller", vendor: nil, product: nil,
                              boundDevice: pad === selectedPad ? name : nil, powerState: "unknown",
                              powerPercent: nil, controls: [])
        }
    }

    private func disconnectGamepad(disableAutomatic: Bool = false) {
        if disableAutomatic { automaticPad = false }
        selectedPad = nil
        release()
        transport?.gamepadState = .disconnected
    }

    private func sampleGamepad() {
        guard boot != nil, let transport, !transport.syncFollowerLocked, !transport.scriptPlaybackActive,
              video.window?.isKeyWindow == true else { return }
        let deadZone: Float = 0.08
        let controllers = GCController.controllers()
        if let selectedPad, !controllers.contains(where: { $0 === selectedPad }) {
            disconnectGamepad()
        }
        if selectedPad == nil, automaticPad,
           let active = controllers.first(where: { controller in
               let profile = controller.physicalInputProfile
               return controller.extendedGamepad != nil &&
                   (profile.buttons.values.contains(where: { $0.value >= deadZone }) ||
                    profile.axes.values.contains(where: { abs($0.value) >= deadZone }))
           }) {
            selectedPad = active
            transport.gamepadState = .connected
            refreshGamepads()
        }
        guard let pad = selectedPad?.extendedGamepad else { return }
        let buttons: [(GCControllerButtonInput?, Int, String)] = [
            (pad.buttonA, 0, "South"), (pad.buttonB, 1, "East"), (pad.buttonX, 2, "West"), (pad.buttonY, 3, "North"),
            (pad.leftShoulder, 4, "LeftBumper"), (pad.rightShoulder, 5, "RightBumper"),
            (pad.leftThumbstickButton, 12, "LeftStick"), (pad.rightThumbstickButton, 13, "RightStick"),
            (pad.buttonMenu, 14, "Start"), (pad.buttonOptions, 15, "Back"), (pad.buttonHome, 16, "Guide"),
        ]
        let mapping = transport.mapping
        let mapped = mapping.editing || transport.gamepadMode == .touch
        if mappedPad != mapped {
            release()
            mappedPad = mapped
        }
        if mapped {
            var pressed = Set(buttons.compactMap { button, _, name in button?.isPressed == true ? name : nil })
            for (name, button) in [("Up", pad.dpad.up), ("Down", pad.dpad.down),
                                  ("Left", pad.dpad.left), ("Right", pad.dpad.right)] where button.isPressed {
                pressed.insert(name)
            }
            for name in padButtons.symmetricDifference(pressed).sorted() {
                transport.onGamepadEvent?(["kind": "button", "control": name, "down": pressed.contains(name)])
            }
            padButtons = pressed
            let axes = ["LeftX": pad.leftThumbstick.xAxis.value, "LeftY": -pad.leftThumbstick.yAxis.value,
                        "RightX": pad.rightThumbstick.xAxis.value, "RightY": -pad.rightThumbstick.yAxis.value,
                        "LeftTrigger": pad.leftTrigger.value, "RightTrigger": pad.rightTrigger.value]
            for (name, raw) in axes {
                let value = abs(raw) < deadZone ? 0 : Double(raw)
                if value != (padAxes[name] ?? 0) {
                    transport.onGamepadEvent?(["kind": "axis", "control": name, "value": value])
                }
                padAxes[name] = value
            }
            return
        }
        let mask = buttons.reduce(0) { $1.0?.isPressed == true ? $0 | (1 << $1.1) : $0 }
        func stick(_ v: Float) -> Int { abs(v) < deadZone ? 0 : Int((v * 32767).rounded()) }
        func trigger(_ v: Float) -> Int { v < deadZone ? 0 : Int((v * 1023).rounded()) }
        func hat(_ v: Float) -> Int { v > 0.5 ? 1 : v < -0.5 ? -1 : 0 }
        let axes = [stick(pad.leftThumbstick.xAxis.value), stick(-pad.leftThumbstick.yAxis.value),
                    stick(pad.rightThumbstick.xAxis.value), stick(-pad.rightThumbstick.yAxis.value),
                    trigger(pad.leftTrigger.value), trigger(pad.rightTrigger.value),
                    hat(pad.dpad.xAxis.value), hat(-pad.dpad.yAxis.value)]
        let report = [mask] + axes
        guard report != lastPad else { return }
        let move = lastPad?.first == mask ? -1 : nil
        lastPad = report
        enqueue(["type": "gamepad", "buttons": mask, "axes": axes], move: move)
    }

}
