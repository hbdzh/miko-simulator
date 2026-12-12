// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct HardwareProfile: Decodable, Identifiable {
    let id: String; let name: String
    let ram_mb: Int; let cpus: Int; let data_mb: Int; let audio: Bool
    let width: Int?; let height: Int?; let form_factor: String?
}
struct AvailableImage: Decodable, Identifiable {
    let api: Int; let tag: String; let abi: String; let installed_in: String?
    let avo_path: String?
    var id: String { avo_path ?? "\(api):\(tag):\(abi)" }
    var package: String { avo_path ?? "system-images;android-\(api);\(tag);\(abi)" }
}
typealias OnboardingCardMaterial = WbCardMaterial

struct CustomResolutionView: View {
    let language: Int
    let onConfirm: (DeviceResolution) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var width: String
    @State private var height: String

    init(language: Int, initialWidth: Int, initialHeight: Int, onConfirm: @escaping (DeviceResolution) -> Void) {
        self.language = language
        self.onConfirm = onConfirm
        _width = State(initialValue: String(initialWidth))
        _height = State(initialValue: String(initialHeight))
    }

    private func text(_ zh: String, _ en: String) -> String { language == 0 ? en : zh }
    private var resolution: DeviceResolution? {
        guard let value = DeviceResolution(width: width, height: height), value.supportedByAvo else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(text("自定义分辨率", "Custom resolution"))
                    .font(.windowHeading)
                Text(text("设置引擎画面的宽度和高度。", "Set the width and height of the engine display."))
                    .font(.system(size: 12)).foregroundStyle(WbColor.textSecondary)
            }
            HStack(alignment: .top, spacing: 12) {
                resolutionField(text("宽度 (px)", "Width (px)"), value: $width)
                resolutionField(text("高度 (px)", "Height (px)"), value: $height)
            }
            Text(resolution == nil
                 ? text("宽度和高度须为 320–2560 之间的整数。", "Width and height must be whole numbers from 320 to 2560.")
                 : text("宽度和高度范围：320–2560 像素。", "Width and height: 320–2560 pixels."))
                .font(.system(size: 11))
                .foregroundStyle(resolution == nil ? WbColor.negative : WbColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(text("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(text("确认", "Confirm")) {
                    guard let resolution else { return }
                    onConfirm(resolution)
                    dismiss()
                }
                .buttonStyle(WbPillButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(resolution == nil)
            }
        }
        .padding(24).frame(width: 420)
        .wbWindowSurface()
    }

    private func resolutionField(_ label: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.system(size: 12, weight: .medium))
            TextField(label, text: value).labelsHidden().textFieldStyle(WbTextFieldStyle())
                .accessibilityLabel(label)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NewDeviceView: View {
    static let sheetSize = NSSize(width: 512, height: 430)
    @ObservedObject var model: CenterModel
    var initialStep = 0
    var inline = false
    var initialShowAdvanced = false
    var automaticallySkipReadyEnvironment = true
    var initialImageInstall = false
    var startAtDeviceSetup = false
    var standaloneImageInstall = false
    var standaloneSDKSetup = false
    private var standaloneEnvironment: Bool { standaloneImageInstall || standaloneSDKSetup }
    var reduceMotionOverride: Bool? = nil
    var onPanelClose: ((@escaping () -> Void) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var step: Int
    @State private var name = ""
    @State private var pendingProfile: String?
    @State private var profiles: [HardwareProfile] = []
    @State private var profilesLoaded = false
    @State private var images: [AvailableImage] = []
    @State private var imagesLoaded = false
    @State private var imageError: String?
    @State private var profile = ""
    @State private var customSelection = DeviceResolutionSelection()
    @State private var showingCustomResolution = false
    @State private var image = ""
    @State private var ram = "4096"
    @State private var cpus = "4"
    @State private var storage = "6"
    @State private var rootMode = "none"
    @State private var audio = true
    @State private var error = ""
    @State private var submission = DeviceCreationSubmission()
    @State private var environmentReturnStep: Int?
    @State private var showAdvanced = false
    @State private var environmentStatus: SDKStatus?
    @State private var initialImagesChecked = false
    @State private var initialSDKChecked = false
    @State private var initialRouteResolved = false
    @State private var directDeviceSetup = false
    @State private var initialized = false
    @State private var environmentError = ""
    init(model: CenterModel, initialStep: Int = 0, inline: Bool = false,
         initialShowAdvanced: Bool = false, automaticallySkipReadyEnvironment: Bool = true,
         initialImageInstall: Bool = false, startAtDeviceSetup: Bool = false,
         standaloneImageInstall: Bool = false, standaloneSDKSetup: Bool = false,
         reduceMotionOverride: Bool? = nil, onPanelClose: ((@escaping () -> Void) -> Void)? = nil) {
        self.model = model
        self.initialStep = initialStep
        self.inline = inline
        self.initialShowAdvanced = initialShowAdvanced
        self.automaticallySkipReadyEnvironment = automaticallySkipReadyEnvironment
        self.initialImageInstall = initialImageInstall
        self.startAtDeviceSetup = startAtDeviceSetup
        self.standaloneImageInstall = standaloneImageInstall
        self.standaloneSDKSetup = standaloneSDKSetup
        self.reduceMotionOverride = reduceMotionOverride
        self.onPanelClose = onPanelClose
        _step = State(initialValue: startAtDeviceSetup ? 3 : min(3, max(0, initialStep)))
        _directDeviceSetup = State(initialValue: startAtDeviceSetup)
        _showAdvanced = State(initialValue: initialShowAdvanced)
    }
    private func closePanel(after completion: @escaping () -> Void = {}) {
        if let onPanelClose { onPanelClose(completion) }
        else { dismiss(); DispatchQueue.main.async(execute: completion) }
    }
    private var saving: Bool { submission.isSaving }
    private var createdSuccessfully: Bool { submission.didCreate }
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    private var resolvingInitialRoute: Bool {
        inline && initialStep == 0 && automaticallySkipReadyEnvironment && !initialRouteResolved
    }

    private var runtimeReady: Bool {
        environmentStatus?.tools_sdk != nil && environmentStatus?.runtime_needs_install != true
    }

    private func resolveInitialRoute() {
        guard resolvingInitialRoute, initialImagesChecked, initialSDKChecked else { return }
        directDeviceSetup = DeviceOnboardingRoute.useDeviceSetup(hasTools: runtimeReady,
                                                                  installedImageCount: images.count)
        step = 3
        initialRouteResolved = true
    }

    private var creation: DeviceCreation {
        DeviceCreation(name: name, image: image, profile: profile, ram: ram, cpus: cpus,
                       storage: storage, root: rootMode, audio: audio,
                       resolution: customSelection.active)
    }
    private var steps: [String] {
        [model.text("运行环境", "Environment"), model.text("引擎配置", "Engine setup")]
    }
    private var validationMessage: String? {
        guard imagesLoaded && !images.isEmpty && !profiles.isEmpty else { return nil }
        do { _ = try creation.parameters(); return nil }
        catch { return model.creationError(error) }
    }

    private func loadProfiles() {
        profilesLoaded = false
        model.call("profile.list") { result in
            profilesLoaded = true
            do {
                profiles = try model.decode(result.get(), as: [HardwareProfile].self)
                profile = profiles.first?.id ?? ""
                applyProfile(profile)
            } catch { self.error = model.readable(error) }
        }
    }

    private func applyProfile(_ id: String) {
        guard let value = profiles.first(where: { $0.id == id }) else { return }
        ram = String(value.ram_mb); cpus = String(value.cpus)
        storage = String(max(2, value.data_mb / 1024))
    }
    private func selectProfile(_ id: String) {
        guard id != profile || customSelection.isCustom else { return }
        if let current = profiles.first(where: { $0.id == profile }),
           ram != String(current.ram_mb) || cpus != String(current.cpus) || storage != String(max(2, current.data_mb / 1024)) {
            pendingProfile = id
        } else {
            profile = id
            customSelection.selectPreset()
            applyProfile(id)
        }
    }

    private func loadImages(preferredImageID: String? = nil, onComplete: @escaping (Bool) -> Void = { _ in }) {
        imagesLoaded = false
        imageError = nil
        model.call("image.list", ["available": false]) { result in
            do {
                let available = try model.decode(result.get(), as: [AvailableImage].self).filter { $0.installed_in != nil }
                images = available
                image = DeviceOnboardingRoute.selectedImage(installed: available.map(\.id), current: image, preferred: preferredImageID)
                imagesLoaded = true
                onComplete(true)
            } catch { imageError = model.readable(error); onComplete(false) }
            initialImagesChecked = true
            resolveInitialRoute()
        }
    }
    var body: some View {
        GeometryReader { geometry in
            let wide = inline && geometry.size.width >= 900 && geometry.size.height >= 600
            let formSheet = !inline && (step == 3 || step == 0)
            VStack(spacing: 0) {
                if !formSheet { wizardHeader }
                ZStack {
                if resolvingInitialRoute {
                    VStack {
                        Spacer()
                        ProgressView(model.text("正在检查 Android 环境…", "Checking Android environment…"))
                        Spacer()
                    }
                    .transition(.opacity)
                } else {
                    VStack(spacing: 0) {
                    ScrollViewReader { scroll in
                    ScrollView {
                        HStack(spacing: wide ? 48 : 0) {
                            if wide {
                                ZStack {
                                    OnboardingArtwork(step: step == 3 ? 1 : 0)
                                        .id(step == 3)
                                        .transition(.opacity)
                                }
                            }
                            VStack(alignment: .leading, spacing: 18) {
                                ZStack(alignment: .topLeading) {
                                    if step == 0 { avoEnvironmentStep.transition(.opacity) }
                                    else { advancedConfigurationStep.transition(.opacity) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if !error.isEmpty {
                                    Text(error).wbFont(WbType.caption).foregroundStyle(WbColor.negative).textSelection(.enabled)
                                }
                                if createdSuccessfully {
                                    HStack {
                                        Text(model.text("引擎已创建，正在刷新列表。", "Engine created. Refreshing the list."))
                                            .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
                                        Button(model.text("刷新", "Refresh")) { model.refresh() }.buttonStyle(.plain).foregroundStyle(WbColor.accentText)
                                    }
                                }
                            }
                            .frame(maxWidth: wide ? 390 : (formSheet ? .infinity : 470), alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: formSheet ? 0 : max(0, geometry.size.height - 164), alignment: formSheet || showAdvanced ? .top : .center)
                        .padding(.horizontal, wide || formSheet ? 24 : 28)
                        .padding(.top, formSheet ? 24 : 8).padding(.bottom, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: showAdvanced) { expanded in
                        guard expanded else { return }
                        DispatchQueue.main.async {
                            withAnimation(WbMotion.scroll.animation(reduceMotion: reduceMotion)) {
                                scroll.scrollTo("onboarding-advanced-fields", anchor: .top)
                            }
                        }
                    }
                    }
                    wizardFooter
                    }
                    .transition(.opacity)
                }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(WbMotion.status.animation(reduceMotion: reduceMotion), value: step)
            }
        }
        .frame(width: inline ? nil : (startAtDeviceSetup ? Self.sheetSize.width : 584),
               height: inline ? nil : (startAtDeviceSetup ? Self.sheetSize.height : 540))
        .frame(maxWidth: inline ? 1100 : nil, maxHeight: inline ? .infinity : nil)
        .background { if !inline { WbWindowSurface() } }
        .alert(model.text("切换硬件配置？", "Switch hardware profile?"),
               isPresented: Binding(get: { pendingProfile != nil }, set: { if !$0 { pendingProfile = nil } }),
               presenting: pendingProfile) { id in
            Button(model.text("保留当前设置", "Keep Current Settings"), role: .cancel) { pendingProfile = nil }
            Button(model.text("使用预设数值", "Use Preset Values")) {
                profile = id
                customSelection.selectPreset()
                applyProfile(id)
            }
        } message: { id in
            if let preset = profiles.first(where: { $0.id == id }) {
                Text(model.text("内存、CPU 和数据盘将设为 \(preset.ram_mb) MB、\(preset.cpus) 核、\(max(2, preset.data_mb / 1024)) GiB。",
                                "Memory, CPU and disk will be set to \(preset.ram_mb) MB, \(preset.cpus) cores and \(max(2, preset.data_mb / 1024)) GiB."))
            }
        }
        .sheet(isPresented: $showingCustomResolution) {
            let selected = profiles.first(where: { $0.id == profile })
            CustomResolutionView(language: model.language,
                                 initialWidth: customSelection.saved?.width ?? selected?.width ?? 1080,
                                 initialHeight: customSelection.saved?.height ?? selected?.height ?? 1920) { resolution in
                customSelection.apply(resolution)
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if !model.usesCenterFixture {
                let defaults = UserDefaults.standard
                let savedMode = defaults.string(forKey: "defaultRootMode") ?? ""
                rootMode = savedMode.isEmpty ? (defaults.bool(forKey: "defaultRootEnabled") ? "magisk" : "none") : savedMode
                model.call("settings.get") { result in
                    if case .success(let value) = result, let data = value as? [String: Any],
                       let mode = data["default_root_mode"] as? String, ["none", "adb", "magisk"].contains(mode) {
                        rootMode = mode
                    }
                }
            }
            if name.isEmpty {
                var number = 1
                while model.devices.contains(where: { $0.name == model.text("引擎 \(number)", "Engine \(number)") }) { number += 1 }
                name = model.text("引擎 \(number)", "Engine \(number)")
            }
            loadProfiles()
            loadImages()
            loadEnvironment()
            if initialImageInstall { openImageInstaller() }
        }
        .onChange(of: model.imageInventoryRevision) {
            loadImages()
        }
        .interactiveDismissDisabled(model.migratingStorage)
    }

    private var wizardHeader: some View {
        HStack(alignment: .center) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WbColor.accentText)
                Text(model.text("miko 模拟器", "miko simulator")).font(.system(size: 15, weight: .semibold))
            }
            Spacer()
            if !inline && !standaloneEnvironment && !directDeviceSetup && !resolvingInitialRoute {
            HStack(spacing: 7) {
                ForEach(0..<steps.count, id: \.self) { index in
                    Capsule()
                        .fill(index == min(step, 1) ? WbColor.textPrimary : WbColor.textSecondary.opacity(0.22))
                        .frame(width: index == min(step, 1) ? 21 : 6, height: 6)
                }
                Text("\(min(step, 1) + 1) / \(steps.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(WbColor.textSecondary)
                    .padding(.leading, 5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.text("第 \(min(step, 1) + 1) 步，共 \(steps.count) 步：\(steps[min(step, 1)])", "Step \(min(step, 1) + 1) of \(steps.count): \(steps[min(step, 1)])"))
            }
        }
        .padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func loadEnvironment(onStatus: @escaping (Bool) -> Void = { _ in }) {
        environmentError = ""
        model.call("sdk.status") { result in
            do { environmentStatus = try model.decode(result.get(), as: SDKStatus.self); onStatus(true) }
            catch { environmentStatus = nil; environmentError = model.text("无法检查 SDK 状态：", "Unable to check SDK status: ") + error.localizedDescription; onStatus(false) }
            initialSDKChecked = true
            resolveInitialRoute()
        }
    }

    private var avoEnvironmentStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.text("检查 Android 运行环境", "Check Android Runtime"))
                .font(.windowHeading).foregroundStyle(WbColor.textPrimary)
            if let status = environmentStatus {
                VStack(spacing: 12) {
                    runtimeRow("Avo", ready: status.runtime_needs_install == false)
                    Divider()
                    runtimeRow("ADB", ready: status.tools_sdk != nil)
                }
                .padding(16).modifier(OnboardingCardMaterial())
                if !runtimeReady {
                    Text(model.text("请使用包含 Avo 和 ADB 的完整 miko 应用，然后重新检测。已有系统镜像可以继续使用。",
                                    "Open a complete miko app with Avo and ADB, then check again. Your existing system images can still be used."))
                        .font(.callout).foregroundStyle(WbColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !environmentError.isEmpty {
                Text(environmentError).font(.caption).foregroundStyle(WbColor.negative).textSelection(.enabled)
            }
            HStack {
                Button(model.text("重新检测", "Check Again")) {
                    loadEnvironment { ok in
                        if ok && runtimeReady && !standaloneEnvironment { returnToEngineConfiguration() }
                    }
                    loadImages()
                }
                .buttonStyle(WbPillButtonStyle())
                Button(model.text("管理系统镜像…", "Manage System Images…"), action: openImageInstaller)
                    .buttonStyle(.plain).foregroundStyle(WbColor.accentText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func runtimeRow(_ name: String, ready: Bool) -> some View {
        HStack {
            Text(name).fontWeight(.medium)
            Spacer()
            Label(runtimeCheckLabel(ready), systemImage: ready ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(ready ? WbColor.textSecondary : WbColor.accentText)
        }
    }

    private func runtimeCheckLabel(_ ready: Bool) -> String {
        ready ? model.text("就绪", "Ready") : model.text("未找到", "Unavailable")
    }

    private func openImageInstaller() {
        model.presentImages(relativeTo: NSApp.keyWindow ?? model.deviceSheetPanel?.window ?? model.centerWindow, fromCreation: true)
    }

    @ViewBuilder private var imageChoices: some View {
        ForEach(images) { item in
            let sameName = images.filter { $0.api == item.api && $0.tag == item.tag && $0.abi == item.abi }
            let version = Device.androidVersionShort(api: item.api)
            let name = images.count == 1 ? version : version + " · " + Device.imageTagLabel(item.tag) + " · " + item.abi
            let source = sameName.count > 1 ? " · " + (item.installed_in ?? item.id) : ""
            Text(name + source).tag(item.id)
        }
    }

    private var imageField: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if let imageError {
                Text(imageError).font(.caption).foregroundStyle(WbColor.negative)
            } else if !imagesLoaded {
                ProgressView().controlSize(.small)
            } else if images.isEmpty {
                Text(model.text("需要先下载或导入 Android 系统镜像。", "Download or import an Android system image to continue."))
                    .font(.callout).foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    if image == images.first?.id {
                        Text(model.text("推荐", "Recommended"))
                            .font(.caption.weight(.medium)).foregroundStyle(WbColor.accentText)
                            .padding(.horizontal, 7).padding(.vertical, 2).background(WbColor.accentContainer, in: Capsule())
                            .fixedSize()
                    }
                    Picker(model.text("系统镜像", "System image"), selection: $image) { imageChoices }
                        .labelsHidden().wbDropdownStyle().disabled(saving)
                        .accessibilityLabel(model.text("系统镜像", "System image"))
                }
                if let item = images.first(where: { $0.id == image }) {
                    let info = images.count == 1 ? ["API \(item.api)", Device.imageTagLabel(item.tag), item.abi] : ["API \(item.api)"]
                    Text(info.joined(separator: "  ·  "))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                }
            }
        }
    }

    private var profileField: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if profiles.isEmpty {
                if profilesLoaded {
                    Button(model.text("重新读取配置", "Reload Profiles")) {
                        error = ""
                        loadProfiles()
                    }.buttonStyle(.plain).foregroundStyle(WbColor.accentText)
                }
                Text(profilesLoaded ? model.text("没有可用的引擎配置。", "No engine profiles available.") : model.text("正在读取…", "Loading…"))
                    .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
            } else {
                Picker(model.text("引擎配置", "Engine profile"), selection: Binding(
                    get: { customSelection.isCustom ? "__custom__" : profile },
                    set: { value in
                        if value == "__custom__" { showingCustomResolution = true }
                        else { selectProfile(value) }
                    })) {
                    ForEach(profiles) { item in Text(item.name).tag(item.id) }
                    Text(model.text("自定义分辨率…", "Custom resolution…")).tag("__custom__")
                }.labelsHidden().wbDropdownStyle().disabled(saving)
                    .accessibilityLabel(model.text("引擎配置", "Engine profile"))
            }
            if let preset = profiles.first(where: { $0.id == profile }) {
                let resolution = (customSelection.active?.width ?? preset.width).flatMap { width in
                    (customSelection.active?.height ?? preset.height).map { "\(width) × \($0)" }
                }
                let memory = Int(ram).flatMap { $0 > 0 && $0.isMultiple(of: 1024) ? "\($0 / 1024) GB" : nil } ?? "\(ram) MB"
                Text([resolution, model.text("\(cpus) 核", "\(cpus) cores"), memory].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.caption.monospacedDigit()).foregroundStyle(WbColor.textSecondary)
            }
            if customSelection.isCustom {
                Button(model.text("修改自定义分辨率…", "Edit custom resolution…")) { showingCustomResolution = true }
                    .buttonStyle(.plain).foregroundStyle(WbColor.accentText)
            }
        }
    }

    private var advancedConfigurationStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.text("新建引擎", "New Engine")).font(.windowHeading)
                .padding(.bottom, 20)
            HStack(spacing: 18) {
                Text(model.text("引擎名称", "Engine name")).fixedSize()
                TextField(model.text("例如：默认引擎", "e.g. Default Engine"), text: $name)
                    .textFieldStyle(WbTextFieldStyle()).controlSize(.large).disabled(saving)
                    .accessibilityLabel(model.text("引擎名称", "Engine name"))
            }
            .padding(.bottom, 18)
            WbDivider()
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.text("系统镜像", "System image"))
                    if imagesLoaded && !images.isEmpty && imageError == nil {
                        Button(model.text("安装其他镜像…", "Install another image…"), action: openImageInstaller)
                            .buttonStyle(.plain).foregroundStyle(WbColor.accentText).font(.caption)
                            .disabled(saving).accessibilityIdentifier("onboarding-install-other-image")
                    }
                }.fixedSize()
                Spacer(minLength: 0)
                imageField
            }.padding(.vertical, 13)
            WbDivider()
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(model.text("引擎配置", "Engine profile")).fixedSize()
                Spacer(minLength: 0)
                profileField
            }.padding(.vertical, 13)
            WbDivider()
            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 12) {
                    WbRowDivider(inset: 0)
                    WbFormRow(label: model.text("内存 (MB)", "Memory (MB)")) {
                        TextField("", text: $ram).textFieldStyle(WbTextFieldStyle()).frame(width: 200).disabled(saving)
                            .accessibilityLabel(model.text("内存 (MB)", "Memory (MB)"))
                    }
                    WbRowDivider(inset: 0)
                    WbFormRow(label: model.text("CPU 核心数", "CPU cores")) {
                        TextField("", text: $cpus).textFieldStyle(WbTextFieldStyle()).frame(width: 200).disabled(saving)
                            .accessibilityLabel(model.text("CPU 核心数", "CPU cores"))
                    }
                    WbRowDivider(inset: 0)
                    WbFormRow(label: model.text("数据盘 (GiB)", "Data disk (GiB)"),
                              detail: model.text("创建后不能直接调整容量。", "Cannot be resized directly after creation.")) {
                        TextField("", text: $storage).textFieldStyle(WbTextFieldStyle()).frame(width: 200).disabled(saving)
                            .accessibilityLabel(model.text("数据盘 (GiB)", "Data disk (GiB)"))
                    }
                    Text(model.text("其他", "Other"))
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(WbColor.textSecondary).padding(.top, 12)
                    WbFormRow(label: model.text("Root 模式", "Root mode")) {
                        Picker(model.text("Root 模式", "Root mode"), selection: $rootMode) {
                            Text(model.text("不启用", "None")).tag("none")
                            Text("Shell Root").tag("adb")
                            Text(model.text("完整 Root（Magisk）", "Full Root (Magisk)")).tag("magisk")
                        }.labelsHidden().wbDropdownStyle().frame(width: 200).disabled(saving)
                            .accessibilityLabel(model.text("Root 模式", "Root mode"))
                    }
                    if rootMode != "none" {
                        Text(rootMode == "adb"
                             ? model.text("Shell Root 需要系统镜像支持 adb root。", "Shell Root requires an image that supports adb root.")
                             : model.text("完整 Root 首次启用时会使用 Magisk 修补引擎启动镜像并重启。", "Full Root uses Magisk to patch the engine boot image and restart on first use."))
                            .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, WbSpace.lg)
                    }
                    WbRowDivider(inset: 0)
                    WbFormRow(label: model.text("应用媒体声音", "App media audio")) {
                        Toggle(model.text("应用媒体声音", "App media audio"), isOn: $audio)
                            .labelsHidden().toggleStyle(.switch).tint(WbColor.accent).disabled(saving)
                    }
                    if !audio {
                        Text(model.text("关闭后启动时静音应用媒体声音，可在运行时调整音量；麦克风和系统提示音单独设置。", "When disabled, app media starts muted and can be adjusted while running. Microphone and system sounds are controlled separately."))
                            .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, WbSpace.lg)
                    }
                }.padding(.top, 10)
            } label: {
                Text(model.text("高级设置", "Advanced Settings"))
            }
            .padding(.vertical, 13)
            .id("onboarding-advanced-fields")
            WbDivider()
            HStack(spacing: 10) {
                Image(systemName: "folder").font(.title3).foregroundStyle(WbColor.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.text("全局存储位置", "Global Storage Location")).font(.callout)
                    let path = model.dataDirectory.map(MikoStorageRoot.root(forData:)) ?? model.text("读取中…", "Loading…")
                    Text(path).font(.caption).foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button(model.text("管理存储…", "Manage Storage…")) {
                    model.settingsCategory = 3
                    model.present(.settings)
                }.buttonStyle(.plain).foregroundStyle(WbColor.accentText).font(.callout).fixedSize()
            }
            .help(model.text("所有引擎、系统镜像和缓存共用此位置。", "Shared by all engines, system images and caches."))
            .padding(.top, 16)
        }
    }

    private func returnToEngineConfiguration() {
        error = ""
        environmentReturnStep = nil
        step = 3
    }

    private var wizardFooter: some View {
        HStack(spacing: 8) {
            if step == 3, initialSDKChecked, !runtimeReady {
                Label(model.text("Avo 或 ADB 未就绪。", "Avo or ADB is unavailable."), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(WbColor.textSecondary)
            } else if step == 3, let validationMessage {
                Text(validationMessage).wbFont(WbType.caption).foregroundStyle(WbColor.negative)
                    .fixedSize(horizontal: false, vertical: true)
                if !showAdvanced && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(model.text("展开高级设置", "Show Advanced Settings")) { showAdvanced = true }
                        .buttonStyle(.plain).foregroundStyle(WbColor.accentText)
                }
            }
            if !standaloneEnvironment && step == 0 && environmentReturnStep != nil {
                Button(action: returnToEngineConfiguration) {
                    Label(model.text("返回引擎配置", "Return to engine setup"), systemImage: "arrow.left")
                }
                .buttonStyle(.plain).foregroundStyle(WbColor.textSecondary).disabled(saving)
                .accessibilityIdentifier("onboarding-back")
            }
            Spacer()
            if !inline {
                Button(step == 0 ? model.text("关闭", "Close") : model.text("取消", "Cancel")) {
                    closePanel()
                }.disabled(saving).keyboardShortcut(.cancelAction)
            }
            if step == 3 {
                if initialSDKChecked && !runtimeReady {
                    onboardingAction(model.text("配置运行环境…", "Configure environment…"), action: {
                        environmentReturnStep = 3
                        directDeviceSetup = true
                        step = 0
                        loadEnvironment()
                    }, disabled: saving)
                } else if imageError != nil {
                    onboardingAction(model.text("重新读取镜像", "Reload Images"), action: { loadImages() }, disabled: saving)
                } else if imagesLoaded && images.isEmpty {
                    onboardingAction(model.text("下载或导入镜像…", "Download or Import Image…"), action: openImageInstaller, disabled: saving)
                } else {
                    onboardingAction(saving ? model.text("正在创建…", "Creating…") : model.text("创建引擎", "Create Engine"), action: create,
                                     disabled: saving || createdSuccessfully || !imagesLoaded || !creation.isValid || profiles.isEmpty || !runtimeReady)
                }
            }
        }
        .buttonStyle(WbPillButtonStyle()).controlSize(.regular)
        .padding(.horizontal, 24).padding(.vertical, 12)
        .overlay(alignment: .top) { WbDivider() }
    }

    @ViewBuilder private func onboardingAction(_ title: String, action: @escaping () -> Void, disabled: Bool) -> some View {
        let button = Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .frame(minWidth: 86, minHeight: 20)
        }
        .disabled(disabled)
        .keyboardShortcut(.defaultAction)
        .tint(WbColor.accent)
        button.buttonStyle(WbPillButtonStyle(prominent: true))
    }
    private func create() {
        let parameters: [String: Any]
        do { parameters = try creation.parameters() }
        catch { self.error = model.creationError(error); return }
        guard submission.begin() else { return }
        model.call("device.create", parameters) { result in
            switch result {
            case .success(let data):
                submission.finish(succeeded: true)
                do {
                    let created = try model.decode(data, as: Device.self)
                    if inline { model.setSharedAppEngine(created.id) }
                    model.selected = created.id; model.details = nil; model.apps = []
                    model.refresh()
                    if !inline { closePanel() }
                    model.showToast(model.text("已创建引擎「\(created.name)」。", "Created engine “\(created.name)”."))
                } catch { self.error = model.text("引擎已创建，但读取结果失败：", "Engine created, but its result could not be read: ") + error.localizedDescription; model.refresh() }
            case .failure(let failure):
                submission.finish(succeeded: false)
                error = inline
                    ? model.text("默认引擎准备失败，请检查详情后重试：", "Could not prepare the default engine. Check the details and try again: ") + model.readable(failure)
                    : failure.localizedDescription
            }
        }
    }
}
