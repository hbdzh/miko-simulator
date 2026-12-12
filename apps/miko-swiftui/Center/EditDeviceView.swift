// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct EditDeviceView: View {
    @ObservedObject var model: CenterModel
    let details: Details
    let onPanelClose: ((@escaping () -> Void) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var category = 0
    @State private var name: String
    @State private var ram: String
    @State private var cores: String
    @State private var width: String
    @State private var height: String
    @State private var density: String
    @State private var syncMacEnvironment: Bool
    @State private var hostWebLinks: Bool
    @State private var rootEnabled: Bool
    @State private var audioEnabled: Bool
    @State private var resolutionPreset: String
    @State private var error = ""
    @State private var saving = false
    @State private var quality = 1
    @State private var qualityLoaded = false
    @State private var originalQuality = 1
    @State private var qualityMessage = ""
    @State private var showingFolderSync = false
    @State private var showingRootStatus = false
    private let resolutionPresets = [("720×1280", "720", "1280"), ("1080×1920", "1080", "1920"), ("1080×2400", "1080", "2400"), ("1280×720", "1280", "720"), ("1920×1080", "1920", "1080")]
    init(model: CenterModel, details: Details, onPanelClose: ((@escaping () -> Void) -> Void)? = nil) {
        self.model = model; self.details = details; self.onPanelClose = onPanelClose
        _name = State(initialValue:details.device.name)
        _ram = State(initialValue:details.config["hw.ramSize"] ?? "")
        _cores = State(initialValue:details.config["hw.cpu.ncore"] ?? "")
        _width = State(initialValue:details.config["hw.lcd.width"] ?? "")
        _height = State(initialValue:details.config["hw.lcd.height"] ?? "")
        _density = State(initialValue:details.config["hw.lcd.density"] ?? "")
        _syncMacEnvironment = State(initialValue: details.sync_mac_environment ?? false)
        _hostWebLinks = State(initialValue: details.host_web_links ?? false)
        _rootEnabled = State(initialValue: details.root_enabled ?? false)
        _audioEnabled = State(initialValue: details.audio_enabled ?? true)
        let resolution = "\(details.config["hw.lcd.width"] ?? "")×\(details.config["hw.lcd.height"] ?? "")"
        _resolutionPreset = State(initialValue:["720×1280", "1080×1920", "1080×2400", "1280×720", "1920×1080"].contains(resolution) ? resolution : "custom")
    }

    private func closePanel(after completion: @escaping () -> Void = {}) {
        if let onPanelClose { onPanelClose(completion) }
        else { dismiss(); DispatchQueue.main.async(execute: completion) }
    }

    var body: some View {
        WbWorkspace {
            WbWindowHeader(title: model.text("引擎配置", "Engine Settings"),
                           detail: "· " + model.engineDisplayName(details.device)) { EmptyView() }
        } navigation: {
            categorySidebar
        } detail: {
            VStack(spacing: 0) {
                Text(categoryNames[category]).font(.windowHeading).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.top, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        configurationPage
                    }
                    .labeledContentStyle(DeviceToolFieldStyle())
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.vertical, 18)
                }
                .id(category)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(saving)
                if !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(WbColor.negative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 22).padding(.vertical, 6)
                }
                DeviceSheetFooter(note: model.text("部分更改将在下次启动引擎时生效。", "Some changes apply the next time the engine starts.")) {
                    Button(model.text("取消", "Cancel")) { closePanel() }
                        .buttonStyle(WbPillButtonStyle()).controlSize(.regular)
                        .disabled(saving)
                        .keyboardShortcut(.cancelAction)
                    Button(model.text("保存", "Save")) { save() }
                        .buttonStyle(WbPillButtonStyle(prominent: true))
                        .disabled(saving)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .disabled(showingFolderSync || showingRootStatus)
        .accessibilityHidden(showingFolderSync || showingRootStatus)
        .interactiveDismissDisabled(saving)
        .overlay {
            if showingRootStatus {
                VStack(spacing: 0) {
                    WbWindowHeader(title: "Root", detail: model.engineDisplayName(details.device)) {
                        Button(model.text("返回配置", "Back to Settings")) { showingRootStatus = false }
                    }
                    FullRootView(model: model, target: RootPresentation(id: details.device.id, name: details.device.name),
                                 onClose: { showingRootStatus = false })
                }.wbWindowSurface(ignoreSafeArea: false).ignoresSafeArea(.container, edges: .top)
            } else if showingFolderSync {
                VStack(spacing: 0) {
                    WbWindowHeader(title: model.text("共享文件夹", "Shared folder"), detail: model.engineDisplayName(details.device)) {
                        Button(model.text("返回配置", "Back to Settings")) { showingFolderSync = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    FolderSyncView(model: model, device: details.device)
                }.wbWindowSurface(ignoreSafeArea: false).ignoresSafeArea(.container, edges: .top)
            }
        }
        .onAppear {
            do {
                guard let path = model.dataDirectory else { qualityMessage = model.text("无法读取数据目录", "Cannot read the data directory"); return }
                quality = Int(try WindowQualityStore(dataDirectory:path,device:details.device.id,avo:!model.usesCenterFixture).load())
                originalQuality = quality
                qualityLoaded = true
            } catch { qualityMessage = error.localizedDescription }
        }
    }

    private var categoryNames: [String] {
        [model.text("常规", "General"), model.text("硬件", "Hardware"),
                     model.text("显示", "Display"), model.text("系统与声音", "System & Sound"),
                     "Root", model.text("存储与共享", "Storage & Sharing"), model.text("重置", "Reset")]
    }

    private var categorySidebar: some View {
        let names = categoryNames
        let symbols = ["gearshape", "cpu", "display", "speaker.wave.2", "lock.shield", "externaldrive", "arrow.counterclockwise"]
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(names.indices, id: \.self) { index in
                WbNavigationButton(title: names[index], icon: symbols[index], selected: category == index) {
                    category = index
                }
                .accessibilityIdentifier("engine-config-category-\(index)")
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var configurationPage: some View {
        switch category {
        case 0:
            DeviceToolPageGroup {
                LabeledContent(model.text("引擎名称", "Engine name")) {
                    TextField("", text: $name)
                        .labelsHidden()
                        .textFieldStyle(WbTextFieldStyle())
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: 280)
                        .disabled(!details.device.stopped || saving)
                        .help(name)
                        .accessibilityLabel(model.text("引擎名称", "Engine name"))
                }
                LabeledContent(model.text("系统镜像", "System image"), value: details.device.imageLabel)
                    .help(details.device.imageLabel)
            }
            if details.host_web_links != nil || details.sync_mac_environment != nil {
                Divider()
                DeviceToolPageGroup(model.text("与 Mac 协作", "Mac integration")) {
                    if details.sync_mac_environment != nil {
                        option(model.text("启动时同步 Mac 系统环境", "Sync Mac settings at startup"),
                               model.text("同步时区、首选语言和深色模式。", "Sync the time zone, preferred languages, and Dark Mode."), $syncMacEnvironment)
                    }
                    if details.host_web_links != nil {
                        option(model.text("在 Mac 浏览器中打开网页链接", "Open web links in the Mac browser"),
                               model.text("下次启动引擎时生效。", "Applies the next time the engine starts."), $hostWebLinks)
                    }
                }
            }
        case 1:
            DeviceToolPageGroup {
                LabeledContent(model.text("内存 (MB)", "Memory (MB)")) {
                    numberField($ram, label: model.text("内存 (MB)", "Memory (MB)"))
                }
                LabeledContent(model.text("CPU 核心数", "CPU cores")) {
                    numberField($cores, label: model.text("CPU 核心数", "CPU cores"))
                }
                hardwareNote
            }.disabled(!details.device.stopped || saving)
        case 2:
            DeviceToolPageGroup(model.text("引擎屏幕", "Engine screen")) {
                LabeledContent(model.text("分辨率", "Resolution")) {
                    Picker("", selection: Binding(get: { resolutionPreset }, set: { selection in
                        resolutionPreset = selection
                        if let preset = resolutionPresets.first(where: { $0.0 == selection }) { width = preset.1; height = preset.2 }
                    })) {
                        Text(model.text("自定义", "Custom")).tag("custom")
                        ForEach(resolutionPresets, id: \.0) { preset in Text(preset.0).tag(preset.0) }
                    }.wbDropdownStyle()
                    .labelsHidden()
                    .frame(width: 180)
                    .accessibilityLabel(model.text("分辨率", "Resolution"))
                }
                if resolutionPreset == "custom" {
                    LabeledContent(model.text("屏幕宽度 (px)", "Screen width (px)")) {
                        numberField($width, label: model.text("屏幕宽度 (px)", "Screen width (px)"))
                    }
                    LabeledContent(model.text("屏幕高度 (px)", "Screen height (px)")) {
                        numberField($height, label: model.text("屏幕高度 (px)", "Screen height (px)"))
                    }
                }
                LabeledContent(model.text("屏幕密度 (dpi)", "Screen density (dpi)")) {
                    numberField($density, label: model.text("屏幕密度 (dpi)", "Screen density (dpi)"))
                }
                hardwareNote
            }.disabled(!details.device.stopped || saving)
            Divider()
            DeviceToolPageGroup(model.text("播放器", "Player")) {
                LabeledContent(model.text("游戏窗口画质", "Game window quality")) {
                    HStack(spacing: WbSpace.sm) {
                        Picker("", selection: $quality) {
                            Text(model.text("流畅", "Smooth")).tag(0)
                            Text(model.text("清晰", "Sharp")).tag(1)
                            Text(model.text("节能", "Power saving")).tag(2)
                        }.wbDropdownStyle()
                        .labelsHidden()
                        .frame(width: 110)
                        .disabled(!qualityLoaded)
                        .accessibilityLabel(model.text("游戏窗口画质", "Game window quality"))
                    }
                }
                Text(model.text("保存后，下次打开游戏窗口时生效。此项不改变游戏帧率。", "Applies the next time the game window opens. This setting does not change the game frame rate."))
                    .font(.caption).foregroundStyle(WbColor.textSecondary)
                if !qualityMessage.isEmpty {
                    Text(qualityMessage).font(.caption).foregroundStyle(WbColor.textSecondary)
                }
            }
        case 3:
            DeviceToolPageGroup {
                if details.audio_enabled != nil {
                    option(model.text("应用媒体声音", "App media audio"),
                           model.text("下次启动时生效。运行中可调节音量，麦克风和系统提示音单独设置。", "Applies on next start. Adjust volume while running. Microphone and system sounds have separate settings."), $audioEnabled)
                    Divider()
                }
                LabeledContent(model.text("摄像头", "Cameras")) {
                    Button(model.text("在工具箱中设置…", "Configure in toolbox…")) {
                        model.openAdvanced(details.device.id, name: details.device.name,
                                           section: 8, relativeTo: NSApp.keyWindow)
                    }.buttonStyle(WbPillButtonStyle()).disabled(saving)
                }
            }
        case 4:
            DeviceToolPageGroup {
                if details.root_enabled != nil {
                    if details.device.root.mode == "adb" {
                        LabeledContent("Shell Root", value: model.text("已启用", "Enabled"))
                    }
                    option(model.text("启用 Magisk Root", "Enable Magisk Root"),
                           model.text("下次启动引擎时生效。", "Applies the next time the engine starts."), $rootEnabled)
                    Divider()
                }
                Button(model.text("查看 Root 状态", "View Root Status")) { showingRootStatus = true }
                    .buttonStyle(WbPillButtonStyle())
                Button(model.text("打开 Root 管理…", "Open Root Management…")) {
                    model.openAdvanced(details.device.id, name: details.device.name, root: true, relativeTo: NSApp.keyWindow)
                }.buttonStyle(WbPillButtonStyle())
            }
        case 5:
            DeviceToolPageGroup(model.text("引擎磁盘", "Engine disk")) {
                if let size = details.data_mib {
                    LabeledContent(model.text("数据盘容量", "Data disk capacity"),
                                   value: ByteCountFormatter.string(fromByteCount: Int64(size) * 1024 * 1024, countStyle: .memory))
                }
                LabeledContent(model.text("磁盘占用", "Disk usage"),
                               value: details.disk_usage.map { ByteCountFormatter.string(fromByteCount:Int64(clamping:$0),countStyle:.file) } ?? "—")
                LabeledContent(model.text("数据目录", "Data folder")) {
                    Text(model.dataDirectory.map(MikoStorageRoot.root(forData:)) ?? "—")
                        .wbFont(WbType.code)
                        .foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.dataDirectory ?? "")
                        .textSelection(.enabled)
                }
            }
            Divider()
            Button(model.text("共享文件夹与同步…", "Shared Folder & Sync…")) { showingFolderSync = true }
                .buttonStyle(WbPillButtonStyle())
        default:
            DeviceToolPageGroup(model.text("恢复出厂设置", "Factory reset")) {
                Text(model.text("删除引擎内的应用与 Android 数据，保留引擎配置和 Mac 共享文件夹。", "Remove apps and Android data while keeping the engine configuration and Mac shared folder."))
                    .foregroundStyle(WbColor.textSecondary)
                Button(model.text("恢复出厂设置…", "Factory Reset…"), role: .destructive) {
                    model.requestReset(details.device.id, relativeTo: model.engineManagementWindow?.window?.attachedSheet) { closePanel() }
                }
                    .disabled(!details.device.stopped || model.busy.contains(details.device.id) || saving)
            }
        }
    }

    private var hardwareNote: some View {
        Text(details.device.stopped
             ? model.text("硬件更改将在下次启动引擎时生效。", "Hardware changes apply the next time the engine starts.")
             : model.text("停止引擎后即可修改硬件。", "Stop the engine before changing its hardware."))
            .font(.caption).foregroundStyle(WbColor.textSecondary)
    }

    private func option(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(WbColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .disabled(!details.device.stopped || saving)
    }

    // MARK: Helpers

    private func numberField(_ value: Binding<String>, label: String) -> some View {
        TextField("", text: value)
            .textFieldStyle(WbTextFieldStyle())
            .multilineTextAlignment(.trailing)
            .frame(width: 110)
            .accessibilityLabel(label)
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = model.text("请输入引擎名称。", "Enter an engine name.")
            return
        }
        guard let r = Int(ram), (1024...16384).contains(r) else {
            error = model.text("内存必须介于 1024 和 16384 MB 之间。", "Memory must be between 1024 and 16384 MB.")
            return
        }
        guard let c = Int(cores), (1...16).contains(c) else {
            error = model.text("CPU 核心数必须介于 1 和 16 之间。", "Enter 1 to 16 CPU cores.")
            return
        }
        guard let resolution = DeviceResolution(width: width, height: height), resolution.supportedByAvo else {
            error = model.text("宽度和高度须为 320–2560 之间的整数。", "Width and height must be whole numbers from 320 to 2560.")
            return
        }
        guard let dpi = Int(density), (72...1000).contains(dpi) else {
            error = model.text("DPI 必须介于 72 和 1000 之间。", "DPI must be between 72 and 1000.")
            return
        }
        let w = resolution.width, h = resolution.height
        var values: [String:Any] = [:]
        if trimmed != details.device.name { values["name"] = trimmed }
        if let previous = details.sync_mac_environment, previous != syncMacEnvironment {
            values["sync_mac_environment"] = syncMacEnvironment
        }
        if let previous = details.host_web_links, previous != hostWebLinks {
            values["host_web_links"] = hostWebLinks
        }
        if let previous = details.root_enabled, previous != rootEnabled {
            values["root_enabled"] = rootEnabled
        }
        if let previous = details.audio_enabled, previous != audioEnabled {
            values["audio_enabled"] = audioEnabled
        }
        for (key,value,old) in [("ram_mb",r,details.config["hw.ramSize"]),("cpus",c,details.config["hw.cpu.ncore"]),("width",w,details.config["hw.lcd.width"]),("height",h,details.config["hw.lcd.height"]),("density",dpi,details.config["hw.lcd.density"])] {
            if String(value) != old { values[key] = value }
        }
        if !details.device.stopped { values.removeAll() }
        let qualityChanged = qualityLoaded && quality != originalQuality
        guard !values.isEmpty || qualityChanged else { closePanel(); return }
        let changes = values
        saving = true
        DeviceSettingsSave.commit(saveDevice: { done in
            guard !changes.isEmpty else { done(.success(())); return }
            var params = changes
            params["device"] = details.device.id
            model.call("device.edit", params) { result in
                switch result {
                case .success:
                    model.refresh()
                    model.refreshCardHardware(details.device.id)
                    if model.selected == details.device.id { model.load(details.device.id) }
                    done(.success(()))
                case .failure(let failure): done(.failure(failure))
                }
            }
        }, saveQuality: {
            guard qualityChanged else { return }
            guard let path = model.dataDirectory else {
                throw CocoaError(.fileNoSuchFile)
            }
            try WindowQualityStore(dataDirectory: path, device: details.device.id, avo: !model.usesCenterFixture).save(UInt8(quality))
        }, completion: { result in
            saving = false
            switch result {
            case .success: closePanel()
            case .failure(.device(let failure)): error = failure.localizedDescription
            case .failure(.quality(let failure)):
                error = (changes.isEmpty
                    ? model.text("画质未能保存，请重试。", "Quality could not be saved. Try again.")
                    : model.text("引擎配置已保存，但画质未能保存，请重试。", "Engine settings were saved, but quality could not be saved. Try again."))
                    + "\n" + failure.localizedDescription
            }
        })
    }
}
