// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation
import UniformTypeIdentifiers

extension CenterModel {
    func setPreference(_ field:String, _ value:Int) {
        call("center.prefs.set",[field:value]) { [weak self] result in
            switch result {
            case .success:
                if field == "language" { self?.language = value; self?.players.values.forEach { $0.transport.language = value } }
                if field == "appearance" { self?.appearance = value }
            case .failure(let error): self?.showError(self?.readable(error) ?? error.localizedDescription)
            }
        }
    }
    func setFrostedWindows(_ enabled: Bool) {
        let previous = frostedWindows
        frostedWindows = enabled
        call("center.prefs.set", ["frosted_windows": enabled]) { [weak self] result in
            if case .failure(let error) = result {
                self?.frostedWindows = previous
                self?.showError(self?.readable(error) ?? error.localizedDescription)
            }
        }
    }
    func setRecordAudio(_ enabled: Bool) {
        call("center.prefs.set", ["record_audio": enabled]) { [weak self] result in
            switch result {
            case .success:
                self?.recordAudio = enabled
                self?.players.values.forEach { $0.transport.recordAudio = enabled }
            case .failure(let error):
                self?.showError(self?.readable(error) ?? error.localizedDescription)
            }
        }
    }
    func chooseFile(device: String, apk: Bool, relativeTo owner: NSWindow? = nil) {
        if apk { chooseAppPackages(device: device, relativeTo: owner); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.prompt = text("发送", "Send")
        panel.message = text("文件将复制到引擎，安装包也只传输。", "Copy files to the engine without installing packages.")
        guard panel.runOwnedModal(for: owner ?? NSApp.keyWindow) == .OK, let url = panel.url else { return }
        sendToEngine(url, device: device)
    }

    func sendToEngine(_ url: URL, device: String) {
        guard !busy.contains(device) else { showError(text("引擎正忙", "Engine is busy")); return }
        showToast(text("正在发送文件…", "Sending file…"))
        operation("file.push", id: device, params: ["local": url.path], then: { [weak self] in
            guard let self else { return }
            self.showToast(self.text("文件已发送", "File sent"))
        })
    }

    func didSaveScreenshot(_ url: URL) {
        titlebarDefaults.set(url.path, forKey: "lastScreenshotPath")
        showToast(text("截图已保存", "Screenshot saved"), action: (text("在访达中显示", "Show in Finder"), {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }))
    }

    func screenshot(device:String) {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]; panel.nameFieldStringValue = text("miko 截图.png", "miko screenshot.png")
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        operation("media.screenshot",id:device,params:["path":url.path], then: { [weak self] in self?.didSaveScreenshot(url) })
    }
    var lastScreenshot: URL? {
        guard let path = titlebarDefaults.string(forKey: "lastScreenshotPath"),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    func openScreenshotFolder() {
        if let lastScreenshot {
            NSWorkspace.shared.activateFileViewerSelecting([lastScreenshot])
            return
        }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/miko",isDirectory:true)
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            if !NSWorkspace.shared.open(folder) { showError(text("无法打开截图目录。", "Cannot open the screenshots folder.")) }
        } catch { showError(error) }
    }
    func toggleRecording(device: String) {
        if players[device]?.transport.recording != .recording, let app = avoAppWindows.recordingApps(device: device).first {
            showError(text("请先在「\(app)」窗口停止录屏。", "Stop recording in the \(app) window first."))
            return
        }
        if let player = players[device], player.transport.linkState.isRunning {
            player.transport.toggleRecording()
            return
        }
        openGame(device)
        func startWhenReady(_ attempts: Int) {
            guard devices.contains(where: { $0.id == device && $0.running }), attempts > 0 else {
                showError(text("设备画面未就绪。", "The device display is not ready."))
                return
            }
            if let player = players[device], player.transport.linkState.isRunning {
                player.transport.toggleRecording()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { startWhenReady(attempts - 1) }
            }
        }
        startWhenReady(100)
    }
    func recordHeadless(device: String, seconds: Int) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = text("miko 后台录屏.mp4", "miko background recording.mp4")
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        operation("media.record", id: device, params: ["path": url.path, "seconds": max(1, seconds)], then: {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        })
    }
    func launch(_ app:AndroidApp, device:String) {
        openGame(device)
        call("app.launch", ["device":device,"package":app.package]) { [weak self] result in
            guard let self, case .failure(let error) = result else { return }
            let message = self.readable(error)
            if let player = self.players[device], let window = player.window,
               window.isVisible, !window.isMiniaturized, let onStatus = player.transport.onStatus {
                onStatus(message)
            } else if self.centerWindow?.isKeyWindow == true {
                self.showError(message)
            } else {
                let alert = NSAlert()
                alert.messageText = self.text("无法启动 \(app.name)", "Could not launch \(app.name)")
                alert.informativeText = message
                alert.addButton(withTitle: self.text("好", "OK"))
                NSApp.activate(ignoringOtherApps: true)
                alert.runOwnedModal()
            }
        }
    }
}
