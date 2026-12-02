// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

extension CenterModel: DeviceToolClient {}

struct MicrophoneToolsView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject var session: MicrophoneSession
    let id: String
    @State private var supported: Bool?
    @State private var capabilityError = ""
    @State private var stopError = ""
    @State private var stoppingExternal = false
    @State private var liveEnabled: Bool?
    @State private var permissionDenied = false
    @State private var liveBusy = false
    @State private var liveError = ""

    init(model: CenterModel, id: String) {
        self.model = model; self.id = id
        session = model.microphoneSession(for: id)
    }
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var device: Device? { model.devices.first { $0.id == id } }
    private var externalJob: JobInfo? {
        model.jobs.first { $0.kind == "audio.inject" && ($0.device == id || (device?.boot_id != nil && $0.device == device?.boot_id)) && $0.isActive }
    }
    private var busy: Bool { session.active || externalJob != nil }

    var body: some View {
        DeviceToolPageGroup {
            VStack(alignment: .leading, spacing: 12) {
                if liveBusy && liveEnabled == nil {
                    ProgressView(t("正在读取麦克风状态…", "Reading Microphone Status…")).controlSize(.small)
                } else if let liveEnabled {
                    Toggle(t("使用 Mac 实时麦克风", "Use Mac microphone"), isOn: Binding(
                        get: { liveEnabled }, set: { setLiveMicrophone($0) }))
                        .disabled(liveBusy || device?.running != true || busy)
                        .accessibilityIdentifier("microphone-live")
                } else {
                    Text(device?.running == true ? t("麦克风状态未知", "Microphone Status Unknown") :
                         t("启动引擎后可读取麦克风状态。", "Start the engine to read its microphone status."))
                    if device?.running == true { Button(t("重新读取", "Retry"), action: loadLiveMicrophone) }
                }
                Text(t("仅对当前引擎生效；停止引擎后自动关闭。启用后，请重新开始 Android 录音。",
                       "Applies only to this engine and turns off when it stops. Restart Android recording after enabling."))
                    .font(.caption).foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                if !liveError.isEmpty { Text(liveError).foregroundStyle(WbColor.negative) }
                if permissionDenied, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    Button(t("打开麦克风隐私设置", "Open Microphone Privacy Settings")) { NSWorkspace.shared.open(url) }
                }
                Divider()
                HStack {
                    Text(t("音频文件", "Audio file")).fontWeight(.medium)
                    Spacer()
                    Button(t("选择 WAV…", "Choose WAV…"), action: choose)
                        .buttonStyle(WbPillButtonStyle())
                        .disabled(busy).accessibilityIdentifier("microphone-choose")
                }
                Text(session.file?.lastPathComponent ?? t("尚未选择文件", "No file selected"))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    .help(session.file?.path ?? "")
                Text(t("支持 8–48 kHz、单声道或双声道 WAV。", "Supports mono or stereo WAV at 8–48 kHz."))
                    .font(.caption).foregroundStyle(WbColor.textSecondary)
                Divider()
                Toggle(t("循环播放", "Loop playback"), isOn: $session.loop)
                    .disabled(busy).accessibilityIdentifier("microphone-loop")
                Text(t("音频文件发送至 Android 麦克风。关闭面板后继续播放，可重新打开停止。",
                       "The audio file feeds the Android microphone. Playback continues after closing this panel; reopen it to stop."))
                    .font(.caption).foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                if supported == true {
                    Text(t("需要镜像支持音频回环和 root shell；请先在 Android 应用中开始录音。", "Requires audio loopback and a root shell in the image. Start recording in the Android app first."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if device?.running != true {
                    Text(t("启动引擎后可播放音频文件。", "Start the engine to play an audio file."))
                        .foregroundStyle(WbColor.textSecondary)
                }
                if supported == false {
                    Text(t("当前引擎不支持音频文件注入；请检查镜像是否提供音频回环和 root shell。", "This engine cannot inject audio files; check whether the image provides audio loopback and a root shell."))
                }
                if supported == nil && capabilityError.isEmpty { ProgressView().controlSize(.small) }
                if !capabilityError.isEmpty {
                    Text(capabilityError).foregroundStyle(WbColor.negative)
                    Button(t("重试", "Retry"), action: loadCapabilities)
                        .buttonStyle(WbPillButtonStyle())
                }
                if busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(session.stopping || stoppingExternal ? t("正在停止…", "Stopping…") : t("正在注入音频…", "Feeding microphone…"))
                    }
                    if let progress = session.progress { ProgressView(value: progress) }
                } else if session.finished && session.error == nil {
                    Text(t("音频注入已结束。", "Microphone playback ended."))
                }
                if let error = session.error { Text(OperationMessages.error(error, language: model.language)).foregroundStyle(WbColor.negative) }
                if !stopError.isEmpty { Text(stopError).foregroundStyle(WbColor.negative) }
            }
        } footer: {
            HStack {
                Button(t("开始播放", "Start playback")) {
                    stopError = ""
                    session.start(device: id, client: model)
                }
                .buttonStyle(WbPillButtonStyle())
                .disabled(busy || liveEnabled != false || session.file == nil || supported != true || device?.running != true)
                .accessibilityIdentifier("microphone-start")
                Button(t("停止", "Stop"), action: stop)
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(!busy || session.stopping || stoppingExternal)
                    .accessibilityIdentifier("microphone-stop")
            }
        }
        .onAppear { loadCapabilities(); loadLiveMicrophone(); model.refreshJobs() }
        .onChange(of: device?.running) { running in
            if running == true { loadLiveMicrophone() } else { liveEnabled = nil; liveError = "" }
        }
        .onChange(of: model.connection.isOnline) { online in
            if online { loadCapabilities(); loadLiveMicrophone(); model.refreshJobs() }
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            // The center stops polling when it knows of no active jobs. While
            // this page is open, also discover new injections from CLI/MCP.
            if model.connection.isOnline && !model.hasActiveJobs { model.refreshJobs() }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.wav]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        if panel.runOwnedModal() == .OK { session.file = panel.url }
    }
    private func loadLiveMicrophone() {
        guard device?.running == true, !liveBusy else { return }
        let boot = device?.boot_id
        liveEnabled = nil; liveBusy = true; liveError = ""
        model.call("microphone.get", ["device": id]) { result in
            liveBusy = false
            guard device?.running == true else { return }
            guard device?.boot_id == boot else { loadLiveMicrophone(); return }
            switch result {
            case .success(let value):
                liveEnabled = (value as? [String: Any])?["enabled"] as? Bool
            case .failure(let error):
                liveError = model.readable(error)
            }
        }
    }
    private func setLiveMicrophone(_ enabled: Bool) {
        liveError = ""; liveBusy = true; permissionDenied = false
        func apply() {
            model.call("microphone.set", ["device": id, "enabled": enabled]) { result in
                liveBusy = false
                switch result {
                case .success: liveEnabled = enabled
                case .failure(let error): liveError = OperationMessages.error(error.localizedDescription, language: model.language)
                }
            }
        }
        guard enabled else { apply(); return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: apply()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted { apply() }
                    else { liveBusy = false; permissionDenied = true; liveError = t("请在系统设置中允许 miko 使用麦克风。", "Allow miko to use the microphone in System Settings.") }
                }
            }
        default:
            permissionDenied = true
            liveBusy = false
            liveError = t("请在系统设置中允许 miko 使用麦克风。", "Allow miko to use the microphone in System Settings.")
        }
    }
    private func loadCapabilities() {
        capabilityError = ""; supported = nil
        model.call("commands.list") { result in
            switch result {
            case .success(let value):
                let ids = RootDevToolsView.commandIDs(value)
                supported = ids.contains("audio.inject") && ids.contains("audio.stop")
            case .failure(let error): capabilityError = OperationMessages.error(error.localizedDescription, language: model.language)
            }
        }
    }
    private func stop() {
        stopError = ""
        if session.active { session.stop(client: model); return }
        // Also stop an injection started by CLI/MCP or before a reconnect.
        stoppingExternal = true
        let job = externalJob?.id
        model.call("audio.stop", ["device": id]) { result in
            if case .success(let value) = result,
               (value as? [String: Any])?["stopped"] as? Bool == false, let job {
                // A CLI/MCP job may also still be reading its input file.
                model.call("jobs.cancel", ["job": job]) { reply in finishStop(reply) }
                return
            }
            finishStop(result)
        }
    }
    private func finishStop(_ result: Result<Any, Error>) {
        stoppingExternal = false
        if case .failure(let error) = result { stopError = OperationMessages.error(error.localizedDescription, language: model.language) }
        model.refreshJobs()
    }
}
