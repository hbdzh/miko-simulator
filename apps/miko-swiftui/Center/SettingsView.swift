// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct CenterPaths: Decodable { let data: String; let cache: String; let logs: String }
struct SDKStatus: Decodable {
    let tools_sdk: String?
    let private_sdk: String?
    /// Writable SDK that Miko installs into (custom root or the private SDK).
    let install_sdk: String?
    /// Set only when the user selected a custom writable install root.
    let custom_sdk: String?
    var runtime_needs_install: Bool? = nil
}
struct CacheEntry: Decodable { let size: UInt64 }
struct AboutInfo: Decodable { let version: String; let repository: String }

private struct AgentRobotBadge: View {
    var body: some View {
        VStack(spacing: 1) {
            Rectangle()
                .fill(WbColor.textSecondary)
                .frame(width: 1.5, height: 3)
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .strokeBorder(WbColor.textSecondary, lineWidth: 1.4)
                .frame(width: 16, height: 12)
                .overlay(
                    HStack(spacing: 4) {
                        Circle().fill(WbColor.textSecondary).frame(width: 2.2, height: 2.2)
                        Circle().fill(WbColor.textSecondary).frame(width: 2.2, height: 2.2)
                    }
                )
        }
        .accessibilityHidden(true)
    }
}

private struct SettingsCard<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WbColor.textSecondary)
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .wbCardSurface(radius: 12)
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(WbColor.textPrimary)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WbColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 46)
    }
}

struct SettingsView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    var onContentHeightChange: (CGFloat) -> Void = { _ in }
    let onClose: () -> Void
    private var category: Int { model.settingsCategory }
    @State private var tileURL = ""
    @State private var mcpBinary = ProcessInfo.processInfo.environment["MIKO_DAEMON_BIN"] ?? "miko"
    @State private var confirmCodexConfig = false
    @State private var confirmWorkBuddyConfig = false
    @State private var paths: CenterPaths?
    @State private var sdkStatus: SDKStatus?
    @State private var messages: [Int: String] = [:]
    @State private var savedMemoryBudget: Int?
    @State private var budgetMessage = ""
    @State private var autoPauseMessage = ""
    @State private var savingAutoPause = false
    private var memoryBudgetValue: Int? { memoryBudgetEnabled ? Int(memoryBudget) : 0 }
    @State private var saving = false
    @State private var cacheBytes: UInt64?
    @State private var imageCount: Int?
    @State private var deviceUsage: [String:UInt64] = [:]
    @State private var about: AboutInfo?
    @State private var confirmCacheClear = false
    @State private var pendingStorageMigration: StorageEstimateInfo?
    @State private var migrationProgressMessage: String?
    @State private var migrationProgressValue: Double?
    @State private var checkingUpdate = false
    @State private var downloadingUpdate = false
    @State private var updateMessage = ""
    @State private var releaseURL: URL?
    @State private var updateAssetURL: URL?
    @State private var updateAssetName: String?
    @State private var autoPauseMinutes = 15
    @State private var memoryBudgetEnabled = false
    @State private var memoryBudget = "80"
    @State private var pauseLoaded = false
    @State private var pauseReadError = ""
    @State private var budgetReadError = ""
    @State private var memoryBudgetLoaded = false
    @State private var diagnosticsAndroidLog = false
    @AppStorage("playerNativeTitlebar") private var nativeTitlebar = false
    @AppStorage("defaultRootMode") private var defaultRootMode = ""
    func load() {
        tileURL = model.tileURL
        loadPolicies()
        loadOtherSettings()
    }
    private func loadPolicies() {
        pauseReadError = ""; budgetReadError = ""
        model.call("memory_budget.get") { result in
            if case .success(let value) = result, let data = value as? [String: Any], let percent = data["percent"] as? Int {
                if !memoryBudgetLoaded || memoryBudgetValue == savedMemoryBudget {
                    memoryBudgetEnabled = percent != 0
                    memoryBudget = String(percent == 0 ? 80 : percent)
                }
                savedMemoryBudget = percent
                memoryBudgetLoaded = true
            } else if case .failure(let error) = result { budgetReadError = model.readable(error) }
            else { budgetReadError = model.text("内存策略无效", "Invalid memory policy") }
        }
        model.call("auto_pause.get") { result in
            if case .success(let value) = result, let data = value as? [String: Any], let minutes = data["minutes"] as? Int {
                autoPauseMinutes = minutes; pauseLoaded = true
            } else if case .failure(let error) = result { pauseReadError = model.readable(error) }
            else { pauseReadError = model.text("空闲策略无效", "Invalid idle policy") }
        }
        model.call("settings.get") { result in
            if case .success(let value) = result, let data = value as? [String: Any],
               let mode = data["default_root_mode"] as? String, ["none", "adb", "magisk"].contains(mode) {
                defaultRootMode = mode
            }
        }
    }
    private func loadOtherSettings() {
        model.call("center.paths") { result in
            do { paths = try model.decode(result.get(),as:CenterPaths.self) }
            catch { messages[3] = error.localizedDescription }
        }
        model.call("sdk.status") { result in
            do { sdkStatus = try model.decode(result.get(),as:SDKStatus.self) }
            catch { messages[3] = error.localizedDescription }
        }
        model.call("cache.list") { result in
            do {
                let entries = try model.decode(result.get(),as:[CacheEntry].self)
                cacheBytes = entries.reduce(0) { total, item in total.addingReportingOverflow(item.size).overflow ? UInt64.max : total + item.size }
            } catch { messages[3] = error.localizedDescription }
        }
        loadImageCount()
        for device in model.devices {
            model.call("device.details",["device":device.id]) { result in
                if let value = try? result.get(), let details = try? model.decode(value,as:Details.self), let bytes = details.disk_usage { deviceUsage[device.id] = bytes }
            }
        }
        model.call("center.about") { result in
            if let value = try? result.get() { about = try? model.decode(value,as:AboutInfo.self) }
        }
    }
    private func loadImageCount() {
        model.call("image.list", ["available": false]) { result in
            do { imageCount = try model.decode(result.get(), as: [AvailableImage].self).filter { $0.installed_in != nil }.count }
            catch { messages[3] = error.localizedDescription }
        }
    }
    func chooseDataLocation() {
        guard !saving, !model.migratingStorage else { return }
        if model.hasActiveRecording || !model.recording.isEmpty || model.hasActiveJobs {
            messages[3] = model.text("请先等待当前录屏和后台任务完成。", "Wait for active recordings and background jobs to finish first.")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = model.text("选择存储目录", "Choose storage folder")
        panel.message = model.text("选择保存引擎、系统镜像和缓存的目录。", "Choose the folder for engines, system images and cache.")
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        if let data = paths?.data, MikoStorageRoot.root(forData: data) == url.standardizedFileURL.path { return }
        let destination = MikoStorageRoot.destination(forRoot: url)
        saving = true
        messages[3] = ""
        model.estimateStorageMigration(to: destination) { result in
            saving = false
            switch result {
            case .success(let estimate):
                pendingStorageMigration = estimate
            case .failure(let error):
                messages[3] = storageErrorMessage(error)
            }
        }
    }
    func startStorageMigration(_ estimate: StorageEstimateInfo) {
        guard !saving, !model.migratingStorage else { return }
        saving = true
        messages[3] = ""
        migrationProgressValue = nil
        migrationProgressMessage = model.text("正在准备迁移…", "Preparing migration…")
        model.migrateStorage(to: estimate.destination, onProgress: { text, progress in
            migrationProgressMessage = text
            migrationProgressValue = progress
        }) { result in
            saving = false
            migrationProgressMessage = nil
            migrationProgressValue = nil
            switch result {
            case .success(let info):
                let sizeText = ByteCountFormatter.string(fromByteCount: Int64(clamping: info.bytes), countStyle: .file)
                messages[3] = model.text(
                    "引擎数据已迁移至 \(info.data)（\(info.files) 个文件，\(sizeText)）。原目录 \(info.previous_data) 已保留。",
                    "Engine data migrated to \(info.data) (\(info.files) files, \(sizeText)). The original folder at \(info.previous_data) was kept."
                )
                load()
            case .failure(let error):
                messages[3] = storageErrorMessage(error)
            }
        }
    }
    private func storageErrorMessage(_ error: Error) -> String {
        OperationMessages.storageError(code: (error as? CenterMessageError)?.code,
                                       message: error.localizedDescription,
                                       language: model.language)
    }
    func showFolder(_ path:String?) {
        guard let path, FileManager.default.fileExists(atPath:path), NSWorkspace.shared.open(URL(fileURLWithPath:path)) else { messages[3] = model.text("无法打开目录。", "Cannot open the folder."); return }
    }
    func checkUpdate() {
        guard let about, let url = URL(string:"https://api.github.com/repos/hbdzh/miko-simulator/releases/latest") else { return }
        checkingUpdate = true; updateMessage = model.text("正在检查更新…", "Checking for updates…")
        releaseURL = nil; updateAssetURL = nil; updateAssetName = nil
        var request = URLRequest(url:url); request.timeoutInterval = 8
        request.setValue("Miko/\(about.version)",forHTTPHeaderField:"User-Agent")
        URLSession.shared.dataTask(with:request) { data, response, _ in
            let parsed = data.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                checkingUpdate = false
                guard status == 200, let tag = parsed?["tag_name"] as? String,
                      let page = parsed?["html_url"] as? String, let destination = URL(string:page),
                      destination.scheme == "https", destination.host == "github.com",
                      destination.path.hasPrefix("/hbdzh/miko-simulator/releases/") else {
                    updateMessage = model.text("无法检查更新，请稍后重试。", "Unable to check for updates. Try again later."); return
                }
                let latest = tag.trimmingCharacters(in:CharacterSet(charactersIn:"v"))
                let newer = latest.compare(about.version,options:.numeric) == .orderedDescending
                updateMessage = newer ? model.text("发现新版本：\(latest)", "New version available: \(latest)") : model.text("已是最新版本。", "You're up to date.")
                if newer {
                    releaseURL = destination
                    if let assets = parsed?["assets"] as? [[String: Any]], let picked = pickUpdateAsset(assets) {
                        updateAssetURL = picked.url
                        updateAssetName = picked.name
                    }
                }
            }
        }.resume()
    }
    private func pickUpdateAsset(_ assets: [[String: Any]]) -> (name: String, url: URL)? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("bundled-image").path
        let hasBundled = bundled.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let candidates: [(String, URL)] = assets.compactMap { asset in
            guard let name = asset["name"] as? String, name.hasSuffix("-arm64.dmg"),
                  let raw = asset["browser_download_url"] as? String, let url = URL(string: raw),
                  url.scheme == "https" else { return nil }
            return (name, url)
        }
        return candidates.first { hasBundled ? $0.0.contains("-android15-arm64.dmg") : !$0.0.contains("-android15-") }
            ?? candidates.first
    }
    private func downloadUpdate() {
        guard !downloadingUpdate, let url = updateAssetURL, let name = updateAssetName else { return }
        downloadingUpdate = true
        updateMessage = model.text("正在下载更新包 \(name)…", "Downloading update \(name)…")
        URLSession.shared.downloadTask(with: url) { tempURL, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                downloadingUpdate = false
                guard error == nil, (200..<300).contains(status), let tempURL else {
                    updateMessage = model.text("下载更新包失败，可在浏览器中手动下载。", "Update download failed. You can download it from the release page.")
                    return
                }
                guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
                let destination = uniqueDownloadDestination(in: downloads, fileName: name)
                do {
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                    updateMessage = model.text(
                        "已下载到「下载/\(destination.lastPathComponent)」。运行中的引擎不受影响，请在方便时替换应用。",
                        "Saved to Downloads/\(destination.lastPathComponent). Running engines stay active until you replace the app."
                    )
                } catch {
                    updateMessage = model.text("保存更新包失败：\(error.localizedDescription)", "Could not save update: \(error.localizedDescription)")
                }
            }
        }.resume()
    }
    private func uniqueDownloadDestination(in folder: URL, fileName: String) -> URL {
        let candidate = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        for index in 2...99 {
            let next = folder.appendingPathComponent("\(stem) (\(index)).\(ext)")
            if !FileManager.default.fileExists(atPath: next.path) { return next }
        }
        return candidate
    }
    var body: some View {
        WbWorkspace {
            WorkspaceTitlebar {
                WbWindowHeader(title: model.text("设置", "Settings")) {
                    if category == 3 && model.settingsShowsImages {
                        Button {
                            model.finishImageManagement()
                        } label: {
                            Label(model.imageReturnTitle, systemImage: "chevron.left")
                        }
                        .buttonStyle(WbPillButtonStyle())
                    }
                }
            }
        } navigation: {
            settingsNavigation
        } detail: {
            if category == 3 && model.settingsShowsImages {
                ImageManagementView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(settingsTitles[category])
                        .font(.windowHeading)
                        .foregroundStyle(WbColor.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    settingsContent
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .tint(WbColor.accent)
        .preferredColorScheme(model.colorScheme)
        .environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
        .onExitCommand { if model.settingsShowsImages { model.finishImageManagement() } else if !saving { onClose() } }
        .sheet(isPresented: $model.compatibilityVisible) {
            if let file = model.compatibilityFile { CompatibilityLibrary(model: model, file: file) }
        }
        .onAppear(perform:load)
        .onChange(of: model.imageInventoryRevision) { _ in loadImageCount() }
        .alert(model.text("配置 Codex？", "Configure Codex?"),isPresented:$confirmCodexConfig) {
            Button(model.text("取消", "Cancel"),role:.cancel) { }
            Button(model.text("配置", "Configure")) {
                let command = mcpBinary
                saving = true
                DispatchQueue.global(qos:.userInitiated).async {
                    let result = Result { try MCPConfiguration.install(command:command) }
                    DispatchQueue.main.async {
                        saving = false
                        switch result {
                        case .success: messages[4] = model.text("配置已保存，请重新打开 Codex 或开始新对话。", "Configuration saved. Reopen Codex or start a new conversation.")
                        case .failure(let error): messages[4] = model.text("无法保存 Codex 配置：", "Could not save Codex configuration: ") + OperationMessages.error(error.localizedDescription,language:model.language)
                        }
                    }
                }
            }
        } message: { Text(model.text("将添加或替换 Codex 中名为 miko 的 MCP 配置，保留其他配置。", "This adds or replaces the MCP entry named miko in Codex and preserves other settings.")) }
        .alert(model.text("配置 WorkBuddy？", "Configure WorkBuddy?"),isPresented:$confirmWorkBuddyConfig) {
            Button(model.text("取消", "Cancel"),role:.cancel) { }
            Button(model.text("配置", "Configure")) {
                let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".workbuddy/mcp.json")
                do {
                    try MCPConfiguration.installWorkBuddy(at:path,command:mcpBinary)
                    messages[4] = model.text("配置已保存，请在 WorkBuddy 中检查 MCP 连接状态。", "Configuration saved. Check the MCP connection status in WorkBuddy.")
                } catch {
                    messages[4] = model.text("无法保存 WorkBuddy 配置：", "Could not save WorkBuddy configuration: ") + OperationMessages.error(error.localizedDescription,language:model.language)
                }
            }
        } message: { Text(model.text("将添加或替换 WorkBuddy 中名为 miko 的 MCP 配置，保留其他配置。", "This adds or replaces the MCP entry named miko in WorkBuddy and preserves other settings.")) }
        .alert(model.text("清理下载缓存？", "Clear download cache?"),isPresented:$confirmCacheClear) {
            Button(model.text("取消", "Cancel"),role:.cancel) { }
            Button(model.text("清理", "Clear"),role:.destructive) {
                saving = true
                model.call("cache.prune") { result in
                    saving = false
                    switch result {
                    case .success: messages[3] = model.text("下载缓存已清理。", "Download cache cleared."); load()
                    case .failure(let failure):
                        if (failure as? CenterMessageError)?.code == "busy" {
                            messages[3] = model.text("镜像正在下载，请完成或取消下载后再清理。", "Finish or cancel the image download before clearing the cache.")
                        } else { messages[3] = OperationMessages.error(failure.localizedDescription, language: model.language) }
                    }
                }
            }
        } message: {
            Text(model.text("将清理下载缓存和未完成的镜像下载，已安装的镜像与引擎数据会保留。",
                            "Downloaded caches and unfinished image downloads will be cleared. Installed images and engine data are kept."))
        }
        .alert(model.text("迁移引擎数据？", "Migrate engine data?"),
               isPresented: Binding(get: { pendingStorageMigration != nil },
                                    set: { if !$0 { pendingStorageMigration = nil } }),
               presenting: pendingStorageMigration) { estimate in
            Button(model.text("取消", "Cancel"), role: .cancel) { pendingStorageMigration = nil }
            Button(model.text("开始迁移", "Migrate")) {
                pendingStorageMigration = nil
                startStorageMigration(estimate)
            }
        } message: { estimate in
            let currentSize = ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate.source_bytes), countStyle: .file)
            let requiredSize = ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate.required_bytes), countStyle: .file)
            Text(model.text(
                "将把现有引擎、镜像数据与设置复制并校验到：\n\(estimate.destination)\n\n当前大小 \(currentSize)，至少需要 \(requiredSize)。原目录会保留，如有运行中的引擎会先停止。",
                "Existing engines, disk images and settings will be copied and verified to:\n\(estimate.destination)\n\nCurrent size: \(currentSize), required space: \(requiredSize). The original folder will be kept; running engines will be stopped first."
            ))
        }
    }

    private var settingsTitles: [String] {
        [model.text("通用", "General"), model.text("窗口", "Windows"),
         model.text("引擎与性能", "Engines & Performance"), model.text("存储与镜像", "Storage & Images"),
         model.text("智能体", "Agents"), model.text("地图服务", "Map Service"),
         model.text("诊断与兼容性", "Diagnostics & Compatibility"), model.text("关于", "About")]
    }

    private var settingsNavigation: some View {
        let titles = [model.text("通用", "General"), model.text("窗口", "Windows"),
                      model.text("引擎", "Engines"), model.text("存储与镜像", "Storage & Images"),
                      model.text("智能体", "Agents"), model.text("地图", "Maps"),
                      model.text("诊断与兼容性", "Diagnostics"), model.text("关于", "About")]
        let symbols = ["gearshape", "macwindow", "cpu", "externaldrive", "sparkles", "map", "checklist", "info.circle"]
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(titles.indices, id: \.self) { index in
                WbNavigationButton(title: titles[index], icon: symbols[index], selected: category == index) {
                    model.settingsShowsImages = false
                    model.settingsCategory = index
                }
                .help(settingsTitles[index])
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Preference panes

    private var settingsContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                switch category {
                case 0: generalSettings
                case 5: mapSettings
                case 1: windowSettings
                case 2: deviceSettings
                case 3: dataPage
                case 4: agentsPage
                case 6: diagnosticsPage
                default: aboutPage
                }
                if category != 5, let message = messages[category], !message.isEmpty {
                    SettingsCard {
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(WbColor.textSecondary)
                            .textSelection(.enabled)
                            .padding(14)
                    }
                }
            }
            .disabled(saving)
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .id(category)
        .scrollBounceBehavior(.basedOnSize)
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var generalSettings: some View {
        SettingsCard(model.text("外观", "Appearance")) {
            AppearancePreviewCard(model: model)
                .padding(14)
        }
        SettingsCard {
            SettingsRow(title: model.text("语言", "Language")) {
                Picker(model.text("语言", "Language"), selection: Binding(get: { model.language }, set: { model.setPreference("language", $0) })) {
                    Text(model.text("简体中文", "Simplified Chinese")).tag(1)
                    Text("English").tag(0)
                }
                .labelsHidden()
                .wbDropdownStyle()
                .frame(width: 160)
            }
            WbDivider().padding(.horizontal, 16)
            SettingsRow(
                title: model.text("窗口模糊透明", "Frosted translucent windows"),
                detail: model.text("开启后所有窗口与面板呈现毛玻璃透明效果。", "Give all windows and panels a frosted translucent glass effect.")
            ) {
                Toggle(model.text("窗口模糊透明", "Frosted translucent windows"), isOn: Binding(
                    get: { model.frostedWindows },
                    set: { model.setFrostedWindows($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            WbDivider().padding(.horizontal, 16)
            SettingsRow(title: model.text("通知", "Notifications")) {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                } label: {
                    Label(model.text("系统设置", "System Settings"), systemImage: "arrow.up.right")
                }
                .buttonStyle(WbPillButtonStyle())
                .help(model.text("打开系统通知设置…", "Open Notification Settings…"))
            }
        }
    }

    private var windowSettings: some View {
        SettingsCard(model.text("默认窗口标题栏", "Default title bar")) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    titlebarChoice(native: false, title: model.text("悬浮标题栏", "Floating"))
                    titlebarChoice(native: true, title: model.text("系统标题栏", "System"))
                }
                Text(model.text("选择后自动保存，下次打开引擎窗口或跟随默认的应用时生效。单独设置过的应用可在“更多”中恢复跟随默认。",
                                "Saved automatically for new engine windows and apps using the default. To reset an app’s override, open More in its window."))
                    .font(.callout).foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            }.padding(16)
        }
    }

    private func titlebarChoice(native: Bool, title: String) -> some View {
        let selected = nativeTitlebar == native
        return Button { nativeTitlebar = native } label: {
            VStack(spacing: 10) {
                ZStack(alignment: .top) {
                    Rectangle().fill(WbColor.accentContainer)
                    Image(systemName: "photo").font(.title).foregroundStyle(WbColor.accentText).padding(.top, 39)
                    HStack(spacing: 4) {
                        ForEach(0..<3) { _ in Circle().frame(width: 6, height: 6) }
                        Spacer()
                        Image(systemName: "ellipsis")
                    }
                    .foregroundStyle(WbColor.textSecondary)
                    .padding(.horizontal, 9).frame(height: 21)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: native ? 0 : 9))
                    .padding(native ? 0 : 7)
                }.frame(height: 86).clipShape(RoundedRectangle(cornerRadius: 7))
                Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? WbColor.accentText : WbColor.textSecondary)
            }
            .padding(9)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? WbColor.accent : Color.primary.opacity(0.12), lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func policyStatus(_ error: String) -> some View {
        if error.isEmpty { ProgressView().controlSize(.small) }
        else {
            HStack(spacing: 8) {
                Text(error).font(.caption).foregroundStyle(WbColor.textSecondary)
                Button(model.text("重试", "Retry"), action: loadPolicies)
                    .buttonStyle(WbPillButtonStyle())
                    .controlSize(.small)
            }
        }
    }
    @ViewBuilder private var deviceSettings: some View {
        SettingsCard(model.text("自动保存", "Saved automatically")) {
            if !model.devices.isEmpty {
                let title = model.text("默认安装引擎", "Default installation engine")
                SettingsRow(
                    title: title,
                    detail: model.text("安装应用时预选此引擎，可在安装时更改。", "Preselected when installing an app. You can choose another engine during installation.")
                ) {
                    Picker(title, selection: Binding(
                        get: { model.sharedAppEngineID ?? "" },
                        set: { model.setSharedAppEngine($0) }
                    )) {
                        Text(model.text("自动选择", "Automatic")).tag("")
                        if model.sharedAppEngineID != nil && !model.devices.contains(where: { $0.id == model.sharedAppEngineID }) {
                            Text(model.text("原引擎不可用", "Engine unavailable")).tag(model.sharedAppEngineID ?? "")
                        }
                        ForEach(model.devices) { engine in Text(engine.name).tag(engine.id) }
                    }
                    .labelsHidden()
                    .wbDropdownStyle()
                    .frame(width: 158)
                }
                WbDivider().padding(.horizontal, 16)
            }
            SettingsRow(
                title: model.text("空闲时暂停引擎", "Pause idle engines"),
                detail: model.text("暂停期间应用、后台任务和通知会暂时停止；使用引擎时自动恢复。", "Apps, background work, and notifications pause until the engine is used again.")
            ) {
                if pauseLoaded && pauseReadError.isEmpty {
                    Picker(model.text("空闲时暂停引擎", "Pause idle engines"), selection: Binding(get: { autoPauseMinutes }, set: { minutes in
                        savingAutoPause = true
                        autoPauseMessage = model.text("正在保存…", "Saving…")
                        model.call("auto_pause.set", ["minutes": minutes]) { result in
                            savingAutoPause = false
                            switch result {
                            case .success:
                                autoPauseMinutes = minutes
                                autoPauseMessage = model.text("空闲暂停已保存。", "Idle pause saved.")
                            case .failure(let error): autoPauseMessage = model.readable(error)
                            }
                        }
                    })) {
                        Text(model.text("从不", "Never")).tag(0)
                        Text(model.text("1 分钟", "1 minute")).tag(1)
                        Text(model.text("5 分钟", "5 minutes")).tag(5)
                        Text(model.text("15 分钟", "15 minutes")).tag(15)
                        Text(model.text("30 分钟", "30 minutes")).tag(30)
                    }
                    .labelsHidden()
                    .wbDropdownStyle()
                    .frame(width: 140)
                    .disabled(savingAutoPause)
                } else {
                    policyStatus(pauseReadError)
                }
            }
            if !autoPauseMessage.isEmpty {
                WbDivider().padding(.horizontal, 16)
                Text(autoPauseMessage)
                    .font(.caption)
                    .foregroundStyle(WbColor.textSecondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            WbDivider().padding(.horizontal, 16)
            SettingsRow(
                title: model.text("共享 Mac 蓝牙 LE", "Share Mac Bluetooth LE"),
                detail: bluetoothSettingDetail
            ) {
                Toggle("", isOn: Binding(
                    get: { model.shareMacBluetooth },
                    set: { model.setShareMacBluetooth($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
        }
        defaultsPage
    }

    struct AppearancePreviewCard: View {
        @ObservedObject var model: CenterModel
        @ObservedObject private var blur = MikoWindowBlur.shared

        var body: some View {
            HStack(alignment: .top, spacing: 16) {
                option(0, title: model.text("跟随系统", "System"))
                option(1, title: model.text("浅色", "Light"))
                option(2, title: model.text("深色", "Dark"))
            }
        }

        private func previewSurface(dark: Bool) -> some View {
            ZStack(alignment: .leading) {
                Rectangle().fill(dark ? MikoColor.surfaceBase.dark : MikoColor.surfaceBase.light)
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().fill(dark ? MikoColor.borderStrong.dark : MikoColor.borderStrong.light)
                        .frame(maxWidth: 52).frame(height: 5)
                    RoundedRectangle(cornerRadius: 3).fill(dark ? MikoColor.surfaceControl.dark : MikoColor.surfaceControl.light)
                        .frame(height: 11)
                }.padding(.horizontal, 12).padding(.top, 15)
            }
        }

        private func option(_ mode: Int, title: String) -> some View {
            Button { model.setPreference("appearance", mode) } label: {
                VStack(spacing: 9) {
                    GeometryReader { geometry in
                        ZStack(alignment: .topLeading) {
                            previewSurface(dark: mode == 2)
                            if mode == 0 {
                                previewSurface(dark: true).mask {
                                    Path { triangle in
                                        triangle.move(to: CGPoint(x: geometry.size.width, y: 0))
                                        triangle.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height))
                                        triangle.addLine(to: CGPoint(x: geometry.size.width * 0.35, y: geometry.size.height))
                                        triangle.closeSubpath()
                                    }.fill()
                                }
                            }
                            HStack(spacing: 3) {
                                ForEach([Color.red, .yellow, .green], id: \.self) { color in
                                    Circle().fill(color).frame(width: 5, height: 5)
                                }
                            }.padding(8)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: WbRadius.md))
                        .overlay(RoundedRectangle(cornerRadius: WbRadius.md).strokeBorder(
                            model.appearance == mode ? WbColor.accent : (blur.isEnabled ? Color.primary.opacity(0.14) : WbColor.borderDefault),
                            lineWidth: model.appearance == mode ? 2 : 1
                        ))
                    }.frame(height: 82)
                    Text(title).foregroundStyle(WbColor.textPrimary).font(.system(size: 13))
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .accessibilityAddTraits(model.appearance == mode ? .isSelected : [])
            .accessibilityLabel(title)
            .accessibilityValue(model.appearance == mode ? model.text("已选择", "Selected") : model.text("未选择", "Not selected"))
        }
    }

    // MARK: - Device defaults

    @ViewBuilder private var defaultsPage: some View {
        SettingsCard(model.text("新引擎默认值", "Defaults for new engines")) {
            SettingsRow(
                title: model.text("默认 Root 模式", "Default root mode"),
                detail: model.text("更改立即保存，作为之后创建引擎时的默认值。", "Changes save immediately as the default for new engines.")
            ) {
                Picker(model.text("默认 Root 模式", "Default root mode"), selection: Binding(
                    get: { defaultRootMode.isEmpty ? (UserDefaults.standard.bool(forKey: "defaultRootEnabled") ? "magisk" : "none") : defaultRootMode },
                    set: { value in
                        defaultRootMode = value
                        model.call("settings.set", ["default_root_mode": value]) { _ in }
                    }
                )) {
                    Text(model.text("不启用", "None")).tag("none")
                    Text("Shell Root").tag("adb")
                    Text(model.text("完整 Root（Magisk）", "Full Root (Magisk)")).tag("magisk")
                }
                .labelsHidden()
                .wbDropdownStyle()
                .frame(width: 180)
            }
        }
        SettingsCard(model.text("全局内存预算 · 手动保存", "Memory budget · Save manually")) {
            if !memoryBudgetLoaded || !budgetReadError.isEmpty {
                policyStatus(budgetReadError)
                    .padding(16)
            } else {
                SettingsRow(title: model.text("限制引擎总内存", "Limit total engine memory")) {
                    Toggle(model.text("限制引擎总内存", "Limit total engine memory"), isOn: $memoryBudgetEnabled).disabled(saving)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                WbDivider().padding(.horizontal, 16)
                SettingsRow(
                    title: model.text("Mac 物理内存的百分比", "Percentage of Mac physical memory"),
                    detail: model.text("按各引擎配置的内存计算；更改只影响之后的引擎启动，不会停止已运行的引擎。", "Based on configured engine memory; changes apply to future starts and do not stop running engines.")
                ) {
                    HStack(spacing: 6) {
                        TextField("10–100", text: $memoryBudget)
                            .textFieldStyle(WbTextFieldStyle())
                            .multilineTextAlignment(.trailing)
                            .frame(width: 60)
                            .disabled(!memoryBudgetEnabled || saving)
                        Text("%")
                            .foregroundStyle(WbColor.textSecondary)
                    }
                }
                WbDivider().padding(.horizontal, 16)
                HStack(spacing: 12) {
                    let dirty = memoryBudgetValue != savedMemoryBudget
                    if !budgetMessage.isEmpty || dirty {
                        Text(budgetMessage.isEmpty ? model.text("尚未保存", "Unsaved changes") : budgetMessage)
                            .font(.caption).foregroundStyle(dirty ? WbColor.warning : WbColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if dirty, let saved = savedMemoryBudget {
                        Button(model.text("撤销更改", "Revert")) {
                            memoryBudgetEnabled = saved != 0
                            memoryBudget = String(saved == 0 ? 80 : saved)
                            budgetMessage = ""
                        }.buttonStyle(WbPillButtonStyle()).disabled(saving)
                    }
                    Button(model.text("保存内存策略", "Save memory policy")) {
                        guard let percent = memoryBudgetValue, !memoryBudgetEnabled || (10...100).contains(percent) else {
                            budgetMessage = model.text("内存预算必须为 10–100%。", "Memory budget must be 10–100%."); return
                        }
                        saving = true
                        budgetMessage = model.text("正在保存内存策略…", "Saving memory policy…")
                        model.call("memory_budget.set", ["percent": percent]) { result in
                            saving = false
                            switch result {
                            case .success:
                                savedMemoryBudget = percent
                                budgetMessage = model.text("内存策略已保存。", "Memory policy saved.")
                            case .failure(let error): budgetMessage = model.readable(error)
                            }
                        }
                    }
                    .buttonStyle(WbPillButtonStyle(prominent: memoryBudgetValue != savedMemoryBudget))
                    .disabled(!memoryBudgetLoaded || saving || !dirty)
                }
                .onChange(of: memoryBudgetValue) { budgetMessage = "" }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: - Data and tools

    @ViewBuilder private var dataPage: some View {
        SettingsCard(model.text("数据目录", "Data Location")) {
            VStack(alignment: .leading, spacing: 10) {
                SettingsPathRow(title: model.text("路径", "Path"),
                                path: paths.map { MikoStorageRoot.root(forData: $0.data) } ?? model.text("读取中…", "Loading…")) {
                    Button(model.text("更改位置…", "Change location…"), action: chooseDataLocation)
                        .buttonStyle(WbPillButtonStyle())
                        .disabled(paths == nil || saving || model.migratingStorage)
                    Button(model.text("显示目录", "Show folder")) { showFolder(paths.map { MikoStorageRoot.root(forData: $0.data) }) }
                        .buttonStyle(WbPillButtonStyle())
                        .disabled(paths == nil)
                }
                if let data = paths?.data, let imageRoot = sdkStatus?.custom_sdk,
                   !MikoStorageRoot.contains(root: MikoStorageRoot.root(forData: data), path: imageRoot) {
                    Text(model.text("位于其他位置的镜像会继续使用原路径。", "Images stored elsewhere keep their existing paths."))
                        .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
                } else {
                    Text(model.text("引擎、系统镜像和缓存统一存放在此目录。", "Engines, system images and cache are stored in this folder."))
                        .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
                }
                if let migrationProgressMessage {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(migrationProgressMessage)
                            .wbFont(WbType.caption)
                            .foregroundStyle(WbColor.textSecondary)
                        AvoSlimProgressBar(value: migrationProgressValue.map { min(1, max(0, $0)) })
                    }
                }
            }
            .padding(16)
        }
        SettingsCard(model.text("存储与镜像", "Storage & Images")) {
            SettingsRow(
                title: model.text("系统镜像", "System images"),
                detail: storageSummary
            ) {
                Button(model.text("管理系统镜像…", "Manage System Images…")) {
                    model.present(.imageManagement, relativeTo: model.settingsWindow?.window)
                }
                .buttonStyle(WbPillButtonStyle())
            }
            WbDivider().padding(.horizontal, 16)
            SettingsRow(title: model.text("下载缓存", "Download cache")) {
                Button(model.text("清理下载缓存…", "Clear download cache…")) { confirmCacheClear = true }
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(saving || cacheBytes == nil || cacheBytes == 0 || model.jobs.contains { $0.kind == "image.install" && $0.isActive })
            }
        }
    }


    private var storageSummary: String {
        let images = imageCount.map(String.init) ?? "…"
        let cache = cacheBytes.map { ByteCountFormatter.string(fromByteCount:Int64(clamping:$0),countStyle:.file) } ?? "…"
        let usedBytes = deviceUsage.values.reduce(UInt64(0)) { total, bytes in
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? UInt64.max : sum
        }
        let used = deviceUsage.isEmpty ? "—" : ByteCountFormatter.string(fromByteCount:Int64(clamping:usedBytes),countStyle:.file)
        return model.text("已安装镜像 \(images) · 下载缓存 \(cache) · 引擎占用 \(used)",
                          "\(images) images · \(cache) cache · \(used) engines")
    }

    // MARK: - Agents

    @ViewBuilder private var agentsPage: some View {
        HStack(alignment: .center, spacing: WbSpace.md) {
            Text(model.text("连接 AI 编程工具，通过 miko 控制 Android 引擎", "Connect AI coding tools to control Android engines through miko"))
                .font(.system(size: 12))
                .foregroundStyle(WbColor.textSecondary)
            Spacer(minLength: WbSpace.sm)
            AgentRobotBadge()
        }

        SettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.text("MCP 服务", "MCP server"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    Spacer(minLength: WbSpace.sm)
                    Text(model.text("服务连接设置", "Connection settings"))
                        .font(.system(size: 11))
                        .foregroundStyle(WbColor.textTertiary)
                }
                Text(model.text("命令路径", "Command path"))
                    .font(.system(size: 12))
                    .foregroundStyle(WbColor.textSecondary)
                HStack(spacing: 8) {
                    TextField("", text: $mcpBinary, prompt: Text("miko"))
                        .textFieldStyle(WbTextFieldStyle())
                        .font(.system(size: 12.5))
                        .accessibilityLabel(model.text("MCP 命令路径", "MCP command path"))
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(mcpBinary, forType: .string)
                        messages[4] = model.text("MCP 命令路径已复制。", "MCP command path copied.")
                    } label: {
                        Image(systemName: WbIcon.copy)
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(mcpBinary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(model.text("复制命令路径", "Copy command path"))
                    .accessibilityLabel(model.text("复制命令路径", "Copy command path"))
                }
                Text(model.text("选择 Miko 可执行文件，用于配置支持 MCP 的客户端。",
                                "Choose the Miko executable to configure MCP-compatible clients."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(WbColor.textSecondary)
            }
            .padding(16)
        }

        SettingsCard(model.text("客户端配置", "Client configuration")) {
            agentClientRow(
                icon: "terminal",
                title: "Codex",
                subtitle: model.text("OpenAI 编程工具", "OpenAI coding tool"),
                onCopy: {
                    guard let text = try? MCPConfiguration.configuration(command: mcpBinary) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    messages[4] = model.text("MCP 配置已复制。", "MCP configuration copied.")
                },
                onConfigure: { confirmCodexConfig = true }
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            WbDivider().padding(.horizontal, 16)

            agentClientRow(
                icon: "desktopcomputer",
                title: "WorkBuddy",
                subtitle: model.text("AI 工作助手", "AI work assistant"),
                onCopy: {
                    guard let data = try? MCPConfiguration.workBuddyConfiguration(command: mcpBinary),
                          let text = String(data: data, encoding: .utf8) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    messages[4] = model.text("MCP 配置已复制。", "MCP configuration copied.")
                },
                onConfigure: { confirmWorkBuddyConfig = true }
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }

        SettingsCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: WbIcon.deviceEmpty)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WbColor.textSecondary)
                    Text(model.text("Android 沙盒与自动化", "Android sandbox & automation"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                }
                Text(model.text("AI 智能体可以连接已创建的引擎，进行截图、点击、界面分析和自动化操作。",
                                "AI agents can use created engines for screenshots, taps, UI inspection and automation."))
                    .font(.system(size: 12))
                    .foregroundStyle(WbColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
    }

    private func agentClientRow(
        icon: String,
        title: String,
        subtitle: String,
        onCopy: @escaping () -> Void,
        onConfigure: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous)
                .fill(Color.primary.opacity(blur.isEnabled ? 0.06 : 0.035))
                .frame(width: 36, height: 36)
                .overlay(
                    RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous)
                        .strokeBorder(blur.isEnabled ? Color.primary.opacity(0.14) : WbColor.borderDefault.opacity(0.8), lineWidth: 1)
                )
                .overlay(
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WbColor.textPrimary)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WbColor.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WbColor.textSecondary)
            }
            Spacer(minLength: WbSpace.sm)
            Button(model.text("复制配置", "Copy config"), action: onCopy)
                .buttonStyle(WbPillButtonStyle(prominent: false))
            Button(model.text("配置…", "Configure…"), action: onConfigure)
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(saving)
        }
    }

    // MARK: - Map service

    @ViewBuilder private var mapSettings: some View {
        SettingsCard {
            SettingsRow(
                title: model.text("地图瓦片地址", "Map tile URL"),
                detail: model.text("留空使用默认服务商。须使用 HTTPS 并包含 {z}、{x}、{y}。打开地图时，服务商会收到请求。",
                                   "Empty uses the default provider. Use HTTPS and include {z}, {x}, {y}; the provider receives requests when the map is opened.")
            ) {
                TextField("", text: $tileURL, prompt: Text(model.text("默认地图服务", "Default map provider")))
                    .labelsHidden()
                    .textFieldStyle(WbTextFieldStyle())
                    .multilineTextAlignment(.leading)
                    .frame(width: 220)
                    .accessibilityLabel(model.text("地图瓦片地址", "Map tile URL"))
            }
            WbDivider().padding(.horizontal, 16)
            HStack(spacing: WbSpace.sm) {
                if let message = messages[5], !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(WbColor.textSecondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button(model.text("保存地图设置", "Save map settings")) {
                    saving = true
                    model.call("center.prefs.set", ["tile_url": tileURL]) { result in
                        saving = false
                        switch result {
                        case .success: model.tileURL = tileURL; messages[5] = model.text("地图设置已保存。", "Map settings saved.")
                        case .failure(let error): messages[5] = error.localizedDescription.contains("Map tile URL must") ? model.text("地图地址必须使用 HTTPS，并包含 {z}、{x} 和 {y}。", "Map tile URL must use HTTPS and contain {z}, {x} and {y}.") : error.localizedDescription
                        }
                    }
                }
                .buttonStyle(WbPillButtonStyle(prominent: tileURL != model.tileURL))
                .disabled(saving || tileURL == model.tileURL)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    // MARK: - About

    @ViewBuilder private var aboutPage: some View {
        SettingsCard {
            VStack(spacing: 14) {
                VStack(spacing: WbSpace.xs + 2) {
                    appIcon
                    Text(model.text("miko 模拟器", "miko simulator"))
                        .wbFont(WbType.headline)
                        .foregroundStyle(WbColor.textPrimary)
                    Text(model.text("安卓模拟器 · 版本 \(about?.version ?? "—")", "Android emulator · version \(about?.version ?? "—")"))
                        .wbFont(WbType.caption)
                        .foregroundStyle(WbColor.textSecondary)
                }
                HStack(spacing: WbSpace.sm) {
                    Button(model.text("检查更新", "Check for updates")) { checkUpdate() }
                        .buttonStyle(WbPillButtonStyle(prominent: true))
                        .disabled(checkingUpdate || downloadingUpdate || about == nil)
                    if updateAssetURL != nil {
                        Button(downloadingUpdate ? model.text("正在下载…", "Downloading…") : model.text("下载安装包", "Download DMG")) { downloadUpdate() }
                            .buttonStyle(WbPillButtonStyle())
                            .disabled(downloadingUpdate)
                    }
                    if let releaseURL {
                        Button(model.text("查看新版本", "View new version")) { NSWorkspace.shared.open(releaseURL) }
                            .buttonStyle(WbPillButtonStyle())
                    }
                    Button(model.text("源代码", "Source code")) {
                        if let value = about?.repository, let url = URL(string: value) { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(about == nil)
                    Button(model.text("许可证", "Licenses")) {
                        if let value = about?.repository, let url = URL(string: value + "/blob/master/NOTICE") { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(about == nil)
                }
                if !updateMessage.isEmpty {
                    Text(updateMessage)
                        .wbFont(WbType.caption)
                        .foregroundStyle(WbColor.textSecondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(20)
        }
    }

    @ViewBuilder private var diagnosticsPage: some View {
        SettingsCard(model.text("诊断", "Diagnostics")) {
            SettingsRow(
                title: model.text("在诊断报告中包含 Android 日志", "Include Android logs in the diagnostic report"),
                detail: model.text("报告包含引擎状态和已有后台日志；可选收集运行中引擎的 Android 日志。暂停或停止的引擎不会被唤醒。报告仅保存到本机，分享前请检查个人信息。", "The report includes engine status and existing background logs. Optionally collect Android logs from running engines; paused or stopped engines are not woken. The report stays on this Mac; review it before sharing.")
            ) {
                Toggle(model.text("在诊断报告中包含 Android 日志", "Include Android logs in the diagnostic report"), isOn: $diagnosticsAndroidLog)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            WbDivider().padding(.horizontal, 16)
            HStack {
                Spacer(minLength: 0)
                if model.compatibilityFile != nil {
                    Button(model.text("兼容性记录…", "Compatibility Records…")) { model.compatibilityVisible = true }
                        .buttonStyle(WbPillButtonStyle())
                }
                Button(model.text("导出诊断报告…", "Export Diagnostic Report…")) {
                    DiagnosticsExport.choose(model: model, includeAndroidLog: diagnosticsAndroidLog)
                }
                .buttonStyle(WbPillButtonStyle())
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder private var appIcon: some View {
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil,
           let icon = NSApp.applicationIconImage {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: WbRadius.xl, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: WbRadius.xl, style: .continuous)
                .fill(WbColor.accentContainer)
                .frame(width: 64, height: 64)
                .overlay(
                    Image(systemName: WbIcon.deviceEmpty)
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(WbColor.textSecondary)
                )
        }
    }

    // MARK: - Small helpers

    private var bluetoothSettingDetail: String {
        let base = model.text("将 Mac 的低功耗蓝牙外设桥接到当前选中的运行中引擎。多开时同一时间仅一台引擎独占蓝牙。", "Bridge Mac Bluetooth LE peripherals to the selected running engine. Only one engine holds the bridge at a time.")
        guard model.shareMacBluetooth else { return base }
        if let activeID = model.activeBluetoothDevice,
           let device = model.devices.first(where: { $0.id == activeID }) {
            let name = model.engineDisplayName(device)
            return base + "\n" + model.text("当前挂载引擎：\(name)", "Attached engine: \(name)")
        }
        return base + "\n" + model.text("当前没有运行中的蓝牙桥接引擎。", "No running engine is currently attached.")
    }

    private func settingsActionButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(WbPillButtonStyle())
            .disabled(disabled)
    }
}

/// A labelled path row used by Settings → Data & tools: title, monospaced path
/// and a row of native actions underneath.
private struct SettingsPathRow<Actions: View>: View {
    var title: String
    var path: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: WbSpace.xs + 1) {
            Text(title)
                .wbFont(WbType.body)
                .foregroundStyle(WbColor.textPrimary)
            Text(path)
                .wbFont(WbType.code)
                .foregroundStyle(WbColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            HStack(spacing: WbSpace.sm) {
                actions()
            }
            .padding(.top, 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, WbSpace.xs)
    }
}
