// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EnginePrimaryAction: View {
    @ObservedObject var model: CenterModel
    let device: Device

    var body: some View {
        switch model.isStartingDevice(device.id) ? .cancelStart : DeviceOverviewPrimaryAction(state: device.status.state) {
        case .start:
            Button(model.text("启动并打开", "Start & Open"), systemImage: "play") { model.startAndOpenDevice(device.id) }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(model.busy.contains(device.id))
        case .stop:
            Button(model.text("打开窗口", "Open Window"), systemImage: "macwindow") { model.focusOrOpenDeviceWindow(device.id) }
                .buttonStyle(WbPillButtonStyle(prominent: true))
        case .cancelStart where model.canCancelStart(device.id):
            Button(model.text("取消启动", "Cancel Start")) { model.stop(device.id) }
                .buttonStyle(WbPillButtonStyle())
        case .cancelStart, .progress:
            ProgressView().controlSize(.small)
                .accessibilityLabel(device.statusText(language: model.language))
        }
    }
}

struct DeviceOverviewView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    let device: Device
    @State private var showAllApps = false
    @State private var advancedExpanded = false
    @State private var appQuery = ""
    @State private var apkTargeted = false

    private var canOperate: Bool { device.running && !model.busy.contains(device.id) && model.busyHolder(for: device.id) == nil }
    private var filteredApps: [AndroidApp] {
        let term = appQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.apps.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.package.localizedCaseInsensitiveContains(term) }
    }

    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var details: Details? { model.details?.device.id == device.id ? model.details : nil }
    private var hardware: DeviceHardware { DeviceHardware(config: details?.config ?? [:]) }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    if let holder = model.busyHolder(for: device.id) {
                        Label(holder, systemImage: WbIcon.busy).foregroundStyle(.secondary)
                    }
                    if let progress = model.progress(for: device.id) {
                        WbProgressLine(text: progress, value: model.bootProgressFraction(for: device.id))
                    }
                    if let error = model.detailsError {
                        HStack {
                            Label(error, systemImage: WbIcon.warning).foregroundStyle(WbColor.negative)
                            Spacer()
                            Button(t("重新读取", "Retry")) { model.retryDetails() }
                                .buttonStyle(WbPillButtonStyle())
                        }
                    }
                    if model.detailsLoading && details == nil {
                        ProgressView(t("正在读取引擎详情…", "Loading engine details…")).controlSize(.small)
                    }
                    if geometry.size.width >= 920 {
                        HStack(alignment: .top, spacing: 20) {
                            informationColumn.frame(width: min(360, geometry.size.width * 0.32))
                            mainColumn.frame(maxWidth: .infinity)
                        }
                    } else {
                        mainColumn
                        informationColumn
                    }
                }
                .padding(geometry.size.width >= 860 ? 32 : 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .accessibilityIdentifier("device-overview:\(device.id)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 20) {
            DevicePreview(model: model, device: device, width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(model.engineDisplayName(device)).font(.windowHeading).lineLimit(2).textSelection(.enabled).help(model.engineDisplayName(device))
                ActionFlowLayout(spacing: 8) {
                    overviewBadge(device.statusText(language: model.language),
                                  symbol: "circle.fill", color: statusTone.color)
                    Text(device.androidVersionShort).font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.primary.opacity(blur.isEnabled ? 0.08 : 0.05), in: Capsule())
                    if device.root.mode != "none" {
                        overviewBadge(rootBadgeText, symbol: "checkmark.seal", color: .purple)
                    }
                }
                ActionFlowLayout(spacing: 8) {
                    EnginePrimaryAction(model: model, device: device)
                    if device.stopped && !model.isStartingDevice(device.id) {
                        Button(t("后台启动", "Start in Background"), systemImage: "play") { model.start(device.id) }
                            .buttonStyle(WbPillButtonStyle()).disabled(model.busy.contains(device.id))
                    }
                    Button(t("引擎配置", "Engine settings"), systemImage: "slider.horizontal.3") {
                        let manager = model.engineManagementWindow?.window
                        model.presentDeviceSettings(device.id, relativeTo: manager?.attachedSheet ?? manager)
                    }.buttonStyle(WbPillButtonStyle()).controlSize(.regular)
                        .disabled(details == nil || model.busy.contains(device.id))
                    Button(t("工具箱", "Toolbox"), systemImage: "wrench.and.screwdriver") {
                        model.openAdvanced(device.id, name: device.name)
                    }.buttonStyle(WbPillButtonStyle()).controlSize(.regular)
                    if device.running && !model.isStartingDevice(device.id) {
                        Button(t("停止", "Stop"), systemImage: "stop") { model.stop(device.id) }
                            .buttonStyle(WbPillButtonStyle()).disabled(model.busy.contains(device.id))
                    }
                    EngineActionsButton(model: model, device: device)
                        .frame(width: 30, height: 28)
                        .background(Color.primary.opacity(blur.isEnabled ? 0.07 : 0.045),
                                    in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
                }.padding(.top, 4)
            }.frame(maxWidth: .infinity, alignment: .leading)

        }
    }

    private var rootBadgeText: String {
        let mode = device.root.mode == "magisk" ? t("已 Root", "Rooted") : "Shell Root"
        return mode + (device.root.magisk_version.map { " · Magisk \($0)" } ?? "")
    }
    private var statusTone: WbStatusTone {
        switch device.status.state {
        case "running": return .running
        case "starting", "booting", "stopping": return .starting
        case "crashed": return .error
        default: return .stopped
        }
    }
    private func overviewBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol).font(.system(size: 12, weight: .medium))
            .foregroundStyle(color).padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.1), in: Capsule())
    }
    private var mainColumn: some View {
        VStack(spacing: 20) {
            OverviewInfoCard(title: t("文件与媒体", "Files & media"), compact: true) {
                HStack {
                    Button(t("共享文件夹", "Shared folder"), systemImage: "folder") {
                        let manager = model.engineManagementWindow?.window
                        model.openSharedFolder(device.id, relativeTo: manager?.attachedSheet ?? manager)
                    }.buttonStyle(WbPillButtonStyle())
                    Spacer()
                }
                if device.running || model.recording.contains(device.id) { mediaActions }
            }
            installedAppsCard
        }
    }
    private var informationColumn: some View {
        deviceInformationCard
    }
    private var installedAppsCard: some View {
        OverviewInfoCard(title: "", compact: !device.running || (!model.appsLoading && model.appsError == nil && filteredApps.isEmpty)) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    appsHeading
                    Spacer(minLength: 8)
                    appSearch.frame(width: 170)
                    installButton
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack { appsHeading; Spacer(); installButton }
                    appSearch
                }
            }
            if let progress = model.appInstallation, progress.device == device.id {
                InstallationStatusView(status: progress)
            }
            if !device.running && model.apps.isEmpty {
                emptyState("square.grid.2x2", t("启动引擎后查看已安装应用。", "Start the engine to see installed apps."))
            } else if model.appsLoading {
                ProgressView(t("正在读取应用…", "Loading apps…")).frame(maxWidth: .infinity, minHeight: 110)
            } else if let error = model.appsError {
                Text(error).font(.callout).foregroundStyle(.secondary)
                Button(t("重试", "Retry")) { model.load(device.id) }
                    .buttonStyle(WbPillButtonStyle())
            } else if filteredApps.isEmpty {
                if model.apps.isEmpty {
                    emptyState("square.grid.2x2", t("尚未安装可启动的应用。", "No launchable apps installed yet."))
                } else {
                    emptyState("magnifyingglass", t("没有匹配的应用。", "No matching apps."))
                    Button(t("清除搜索", "Clear Search")) { appQuery = "" }.buttonStyle(.link)
                }
            } else {
                appsGrid
                if filteredApps.count > 6 {
                    Button(showAllApps ? t("收起应用列表", "Show fewer apps") : t("查看全部 \(filteredApps.count) 个应用", "Show all \(filteredApps.count) apps")) {
                        showAllApps.toggle()
                    }.buttonStyle(.link)
                }
            }
            if device.running, let note = model.appsNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            if device.running || !model.apps.isEmpty {
                HStack(alignment: .center, spacing: 12) {
                    if device.running {
                        Label(t("拖入安装包即可安装", "Drop an app package to install"), systemImage: "shippingbox")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help("APK · XAPK · APKM · APKS")
                    }
                    Spacer(minLength: 0)
                    if device.running {
                        Button(t("刷新应用", "Refresh apps"), systemImage: WbIcon.refresh) { model.load(device.id) }
                            .buttonStyle(.borderless).disabled(model.appsLoading)
                    }
                }
            }
        }
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(apkTargeted ? WbColor.accent : .clear, lineWidth: 2) }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $apkTargeted, perform: receiveAPK)
        .accessibilityIdentifier("overview-installed-apps")
    }
    private var appsGrid: some View {
        let displayed = showAllApps ? filteredApps : Array(filteredApps.prefix(6))
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 20)], spacing: 0) {
            ForEach(Array(displayed.enumerated()), id: \.element.id) { index, app in
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        WbAppIcon(symbol: WbIcon.appEmpty, imagePath: app.icon, size: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).help(app.name)
                            Text(app.package).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).help(app.package)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        AppInstanceButton(model: model, windows: model.avoAppWindows, app: app, engine: device)
                            .labelStyle(.iconOnly).buttonStyle(WbPillButtonStyle())
                            .accessibilityHint(app.name)
                        Menu {
                            Button(t("键位映射…", "Key Mapping…")) { model.avoAppWindows.openMapping(app, device: device.id) }
                            Button(device.running ? t("兼容性诊断…", "Compatibility Check…") : t("兼容性诊断（需启动引擎）", "Compatibility Check (start engine first)")) { model.diagnoseApp(app, device: device) }
                                .disabled(!device.running)
                            Button(t("卸载…", "Uninstall…"), role: .destructive) { model.uninstallLibraryApp(app, device: device) }
                        } label: {
                            Label(t("管理 \(app.name)", "Manage \(app.name)"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(model.busy.contains(device.id))
                    }.padding(.vertical, 10)
                    if index < displayed.count - 1 { WbDivider() }
                }
            }
        }
    }
    private var appsHeading: some View {
        HStack(spacing: 8) {
            Text(t("已安装应用", "Installed apps")).font(.system(size: 13, weight: .semibold))
            if (device.running || !model.apps.isEmpty) && !model.appsLoading && model.appsError == nil {
                Text("\(model.apps.count)").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }.fixedSize()
    }
    private var appSearch: some View {
        NativeSearchField(text: $appQuery, placeholder: t("搜索应用", "Search apps"), identifier: "overview-app-search")
            .frame(height: 30).disabled((!device.running && model.apps.isEmpty) || model.appsLoading)
    }
    private var installButton: some View {
        Button(t("安装应用", "Install Apps"), systemImage: "plus") {
            model.chooseAppPackages(device: device.id)
        }.buttonStyle(WbPillButtonStyle()).controlSize(.large)
            .disabled(model.busy.contains(device.id) || model.installingAppPackages)
            .accessibilityIdentifier("overview-install-apk")
    }
    private func receiveAPK(_ providers: [NSItemProvider]) -> Bool {
        model.receiveAppPackages(providers, preferredDevice: device.id)
    }
    private var mediaActions: some View {
        ActionFlowLayout(spacing: 16) {
            Button(t("截图", "Screenshot"), systemImage: "camera") { model.screenshot(device: device.id) }
                .disabled(!canOperate)
            Button(model.recording.contains(device.id) ? t("停止引擎录屏", "Stop engine recording") : t("录制引擎画面", "Record engine screen"), systemImage: "video") {
                model.toggleRecording(device: device.id)
            }.disabled(!canOperate && !model.recording.contains(device.id))
            Button(t("发送文件", "Send file"), systemImage: "arrow.up.doc") { model.chooseFile(device: device.id, apk: false) }
                .disabled(!canOperate)
        }
        .buttonStyle(.borderless).font(.system(size: 12)).controlSize(.small)
        .accessibilityIdentifier("overview-media-actions")
    }
    private var deviceInformationCard: some View {
        OverviewInfoCard(title: t("引擎信息", "Engine information"), compact: true) {
            infoRow("Android", device.androidVersion)
            WbDivider()
            infoRow("CPU", t("\(hardware.cores) 核", "\(hardware.cores) cores"))
            WbDivider()
            infoRow(t("内存", "RAM"), hardware.memoryGB)
            WbDivider()
            infoRow(t("分辨率", "Resolution"), "\(hardware.width) × \(hardware.height)")
            WbDivider()
            infoRow("DPI", hardware.density)
            WbDivider()
            infoRow(t("磁盘占用", "Disk usage"), details?.disk_usage.map {
                ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file)
            } ?? "—")
            WbDivider()
            DeviceAdvancedInformation(model: model, device: device, isExpanded: $advancedExpanded)
            if advancedExpanded { sessionSection }
        }
        .accessibilityIdentifier("overview-device-information")
    }
    private func emptyState(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.tertiary)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
    }
    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var sessionSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("会话", "Session")).font(.system(size: 13, weight: .semibold))
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                infoRow(t("运行时长", "Uptime"), model.sessionUptime(device) ?? "—")
            }
            infoRow(t("上次启动", "Last started"), model.sessionStarted(device) ?? "—")
            infoRow(t("控制状态", "Control"), model.busyHolder(for: device.id)
                    ?? (model.players[device.id] != nil ? t("引擎窗口已打开", "Device window open") : t("应用中心", "App Center")))
        }.padding(.top, 14)
    }
}

private struct OverviewInfoCard<Content: View>: View {
    let title: String
    var compact = false
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            if !title.isEmpty { Text(title).font(.system(size: 13, weight: .semibold)).padding(.bottom, 4) }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(WbCardMaterial(radius: 12))
    }
}

/// Less frequently used identifiers and connection details stay on the overview.
struct DeviceAdvancedInformation: View {
    @ObservedObject var model: CenterModel
    let device: Device
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                row(model.text("Root 模式", "Root mode"), DeviceFormatting.modeName(device.root.mode, language: model.language))
                row(model.text("镜像", "Image"), device.imageLabel)
                row(model.text("序列号", "Serial"), device.runtime?.adb_serial ?? "—")
                row("Magisk", device.root.magisk_version ?? "—")
                row(model.text("验证", "Verified"), verificationText)
                row(model.text("引擎 ID", "Engine ID"), device.id, canCopy: true)
                if model.usesCenterFixture {
                    row(model.text("SDK 路径", "SDK path"), device.sdk_root, canCopy: true)
                    row(model.text("进程 ID", "Process ID"), device.runtime?.pid.map(String.init) ?? "—")
                }
            }
            .padding(.top, 16)
            .padding(.bottom, 4)
        } label: {
            Text(model.text("高级信息", "Advanced information"))
                .font(.system(size: 13, weight: .semibold))
        }
        .accessibilityIdentifier("device-advanced-information")
        .padding(.top, 8)
    }

    private var verificationText: String {
        switch device.root.health {
        case "ok":
            let date = DeviceFormatting.when(device.root.verified_at, language: model.language)
            return date.isEmpty ? model.text("已验证", "Verified") : model.text("已验证 · \(date)", "Verified · \(date)")
        case "failed": return model.text("验证失败", "Verification failed")
        default: return model.text("尚未验证", "Not verified")
        }
    }

    private func row(_ label: String, _ value: String, canCopy: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if canCopy {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Image(systemName: WbIcon.copy)
                }
                .buttonStyle(WbPillButtonStyle())
                .help(model.text("复制", "Copy") + " " + label)
                .accessibilityLabel(model.text("复制", "Copy") + " " + label)
            }
        }
    }
}
