// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import Foundation
import UniformTypeIdentifiers

// MARK: - Device center

struct EngineActionsButton: View {
    @ObservedObject var model: CenterModel
    let device: Device

    var body: some View {
        DeviceMoreButton(model: model, device: device, showRoot: { _ in model.openRootStatus(device) })
    }
}

/// AppKit keeps attributed menu titles, unlike SwiftUI's native Menu bridge.
struct DeviceMoreButton: NSViewRepresentable {
    @ObservedObject var model: CenterModel
    let device: Device

    var showRoot: ((RootPresentation) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(frame: .zero)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
        context.coordinator.button = button
        button.target = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.parent = self
        button.identifier = NSUserInterfaceItemIdentifier("miko-device-more:\(device.id)")
        button.toolTip = model.text("更多引擎操作", "More engine actions")
        button.setAccessibilityLabel(model.text("更多引擎操作：\(model.engineDisplayName(device))", "More actions for \(model.engineDisplayName(device))"))
    }

    final class Coordinator: NSObject {
        weak var button: NSButton?
        var parent: DeviceMoreButton
        init(_ parent: DeviceMoreButton) { self.parent = parent }
        @objc func showMenu(_ button: NSButton) {
            menu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        }
        func menu() -> NSMenu {
            let model = parent.model, device = parent.device
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ zh: String, _ en: String, _ tag: Int, enabled: Bool = true, destructive: Bool = false) {
                let item = NSMenuItem(title: model.text(zh, en), action: #selector(performAction(_:)), keyEquivalent: "")
                item.target = self; item.tag = tag; item.isEnabled = enabled
                let symbols = [20: "play", 19: "stop", 17: "waveform.path.ecg", 6: "shield", 12: "arrow.clockwise", 13: "trash", 14: "moon.zzz", 15: "doc.on.doc", 16: "arrow.counterclockwise"]
                if let symbol = symbols[tag], let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                    if destructive && enabled,
                       let redImage = image.withSymbolConfiguration(.init(paletteColors: [.systemRed])) {
                        redImage.isTemplate = false
                        item.image = redImage
                    } else {
                        image.isTemplate = true
                        item.image = image
                    }
                    #if compiler(>=6.4)
                    if #available(macOS 27.0, *) {
                        item.preferredImageVisibility = .visible
                    }
                    #endif
                }
                if destructive && enabled {
                    item.attributedTitle = NSAttributedString(string: item.title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.systemRed])
                }
                menu.addItem(item)
            }
            if device.stopped { add("后台启动", "Start in Background", 20, enabled: !model.busy.contains(device.id)) }
            if device.running { add("停止", "Stop", 19, enabled: !model.busy.contains(device.id)) }
            if !device.stopped && model.fullRoot[device.id] != nil { add("查看 Root 配置", "View root setup", 6) }
            if !device.stopped {
                add("重启", "Restart", 12, enabled: device.running && !model.busy.contains(device.id))
            }
            if device.running { add("系统状态…", "System Status…", 17) }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            add("克隆引擎", "Clone engine", 15, enabled: device.stopped && !model.busy.contains(device.id) && !model.batchOperations.running)
            add("恢复出厂设置…", "Factory reset…", 16, enabled: device.stopped && !model.busy.contains(device.id), destructive: true)
            add("删除引擎", "Delete engine", 13, enabled: device.stopped && !model.busy.contains(device.id), destructive: true)
            return menu
        }
        @objc func performAction(_ item: NSMenuItem) {
            let model = parent.model, device = parent.device
            switch item.tag {
            case 20: model.start(device.id)
            case 19: model.stop(device.id)
            case 6: parent.showRoot?(RootPresentation(id: device.id, name: device.name))
            case 12: model.restart(device.id)
            case 13: model.requestDeletion(device.id, relativeTo: button?.window)
            case 15: model.beginBatch(.clone, ids: [device.id])
            case 16: model.requestReset(device.id, relativeTo: button?.window)
            case 17: model.openSystemStatus(device: device.id)
            default: break
            }
        }
    }
}

private struct CenterAPKDrop: ViewModifier {
    @ObservedObject var model: CenterModel
    func body(content: Content) -> some View {
        content.onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            model.receiveAppPackages(providers)
        }
    }
}

struct CenterView: View {
    @ObservedObject var model: CenterModel
    @State private var librarySection: AppLibrarySection = .all
    @State private var appQuery = ""

    // MARK: Body

    var body: some View {
        let base = ZStack {
            GeometryReader { _ in
                VStack(spacing: WbSpace.zero) {
                    if ProcessInfo.processInfo.environment["MIKO_UI_PREVIEW"] == "1" {
                        Label(model.text("界面预览 · 测试设备，未连接真实模拟器", "UI preview · Test devices; no real emulator connected"), systemImage: "eye")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, WbSpace.lg).padding(.vertical, WbSpace.sm)
                    }
                    if !model.connection.isOnline {
                        ConnectionStatusPill(model: model).padding(.horizontal, WbSpace.lg).padding(.top, WbSpace.sm)
                    }
                    layout
                        .overlay(alignment: .bottom) {
                            if !model.toastInEngineWindow, model.isEmptyDeviceLibrary, let toast = model.toast {
                                ToastOverlay(toast: toast, action: model.toastAction) { model.dismissToast() }
                                    .frame(maxWidth: 440)
                                    .padding(.horizontal, WbSpace.lg)
                            }
                        }
                    let fullDevices = model.devices.filter { $0.running && $0.disk_full == true }
                    if !fullDevices.isEmpty {
                        Label(model.text("存储空间不足，\(fullDevices.map(\.name).joined(separator: "、")) 的写入正在等待。请释放设备存储所在磁盘的空间。",
                                         "Storage is full. Writes for \(fullDevices.map(\.name).joined(separator: ", ")) are waiting. Free space on the disk containing the devices."), systemImage: WbIcon.warning)
                            .wbFont(WbType.caption)
                            .foregroundStyle(WbColor.warning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, WbSpace.lg)
                            .padding(.bottom, WbSpace.sm)
                            .accessibilityIdentifier("device-disk-full-warning")
                    }
                    if !model.notice.isEmpty {
                        HStack(alignment: .top, spacing: WbSpace.sm) {
                            Label(model.displayNotice, systemImage: WbIcon.info)
                                .wbFont(WbType.caption).textSelection(.enabled)
                            Spacer(minLength: WbSpace.sm)
                            Button { model.notice = "" } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(model.text("关闭提示", "Dismiss message"))
                        }
                        .foregroundStyle(WbColor.textSecondary)
                        .padding(.horizontal, WbSpace.lg)
                        .padding(.bottom, WbSpace.sm)
                    }
                }
            }
        }
        .frame(minWidth:800,minHeight:550)
        .tint(WbColor.accent)
        .background(CenterWindowChrome(model: model).frame(width: 0, height: 0))
        .environment(\.locale, Locale(identifier:model.language == 0 ? "en" : "zh-Hans"))
        .preferredColorScheme(model.colorScheme)
        return base
        .accessibilityHidden(model.formBlocks(model.centerWindow))
        .onChange(of: model.isEmptyDeviceLibrary) { _, empty in
            if empty {
                model.deviceQuery = ""
                appQuery = ""
                librarySection = .all
                model.appLibrarySection = .all
            }
        }
        .onChange(of: model.appLibrarySection) { _, section in
            if let section { librarySection = section == .home ? .all : section }
        }
        .modifier(CenterAPKDrop(model: model))
        .sheet(item: Binding(get: { model.sheet == .setupSDK ? model.sheet : nil },
                             set: { if $0 == nil { model.dismissSDKSheet() } }), onDismiss: model.sdkSheetDidDismiss) { _ in
            NewDeviceView(model: model, standaloneSDKSetup: true)
                .environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
        }
        .alert(model.text("重新安装应用？", "Reinstall the app?"),
               isPresented: Binding(get: { model.reinstallPrompt != nil },
                                     set: { if !$0 { model.cancelSignatureConflictReinstall() } }),
               presenting: model.reinstallPrompt) { _ in
            Button(model.text("取消", "Cancel"), role:.cancel) { model.cancelSignatureConflictReinstall() }
            Button(model.text("卸载并重新安装", "Uninstall and reinstall"), role:.destructive) { model.confirmSignatureConflictReinstall() }
        } message: { prompt in
            let name = prompt.apkName
            let zh = "“\(name)”与设备上已安装的应用签名不一致。继续会先卸载现有应用，并删除其应用数据。"
            let en = "“\(name)” was signed with a different key than the installed app. Continuing uninstalls the existing app first, which deletes its data."
            Text(model.text(zh, en))
        }
    }

    // MARK: Layout

    @ViewBuilder private var layout: some View {
        if model.isEmptyDeviceLibrary {
            NewDeviceView(model: model, inline: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    WbWindowSurface()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            navigationLayout
        }
    }

    private var navigationLayout: some View {
        VStack(spacing: 0) {
            AppLibraryView(model: model, section: $librarySection, query: $appQuery)
            CenterFooter(model: model)
        }
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .bottom) { libraryToast }
    }

    @ViewBuilder private var libraryToast: some View {
        if !model.toastInEngineWindow, !model.isEmptyDeviceLibrary, let toast = model.toast {
            ToastOverlay(toast: toast, action: model.toastAction) { model.dismissToast() }
                .frame(maxWidth: 440)
                .padding(.horizontal, WbSpace.lg)
        }
    }

 }

private struct EngineManagementView: View {
    @ObservedObject var model: CenterModel
    private var selectedDevice: Device? { model.devices.first { $0.id == model.selected } }

    var body: some View {
        ZStack {
            let listVisible = (model.enginePage == nil || configuring) && (model.showingAllDevices || selectedDevice == nil)
            AllDevicesView(model: model, showsTitlebar: listVisible)
                .opacity(listVisible ? 1 : 0)
                .disabled(!listVisible)
                .accessibilityHidden(!listVisible)
                .allowsHitTesting(listVisible)
            switch model.enginePage {
            case .sharing(let device):
                VStack(spacing: 0) {
                    pageHeader(device, model.text("共享文件夹", "Shared folder"), back: model.finishEnginePage)
                    FolderSyncView(model: model, device: device).id(device.id)
                }.ignoresSafeArea(.container, edges: .top)
            case .root(let device):
                VStack(spacing: 0) {
                    pageHeader(device, "Root", back: model.finishEnginePage)
                    FullRootView(model: model, target: RootPresentation(id: device.id, name: device.name), onClose: model.finishEnginePage).id(device.id)
                }.ignoresSafeArea(.container, edges: .top)
            case .configuration, nil:
                if !model.showingAllDevices, let device = selectedDevice {
                    VStack(spacing: 0) {
                        pageHeader(device, model.text("概览", "Overview"), back: model.showAllDevices)
                        DeviceOverviewView(model: model, device: device).id(device.id)
                    }.ignoresSafeArea(.container, edges: .top)
                }
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if model.toastInEngineWindow, let toast = model.toast {
                    ToastOverlay(toast: toast, action: model.toastAction) { model.dismissToast() }
                        .frame(maxWidth: 440).padding(WbSpace.lg)
                }
            }
            .sheet(isPresented: Binding(get: { configuring }, set: { presented in
                if !presented && configuring { model.finishEnginePage() }
            })) {
                if case .configuration(let details) = model.enginePage {
                    EditDeviceView(model: model, details: details) { completion in
                        model.finishEnginePage()
                        completion()
                    }
                    .frame(width: 720, height: 540)
                    .interactiveDismissDisabled()
                }
            }
            .environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
            .preferredColorScheme(model.colorScheme)
    }

    private var configuring: Bool {
        if case .configuration = model.enginePage { return true }
        return false
    }

    private func pageHeader(_ device: Device, _ section: String, back: @escaping () -> Void) -> some View {
        WorkspaceTitlebar {
            WbWindowHeader(title: section, detail: "· " + model.engineDisplayName(device)) {
                Button(action: back) { Label(model.text("返回", "Back"), systemImage: "chevron.backward") }
                    .buttonStyle(WbPillButtonStyle())
            }
        }
    }

}

final class EngineManagementWindowController: NSWindowController, NSWindowDelegate {
    private weak var model: CenterModel?
    private var languageUpdate: AnyCancellable?
    private var appearanceUpdate: AnyCancellable?

    init(model: CenterModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        languageUpdate = model.$language.sink { [weak window] language in
            window?.title = t("引擎管理", "Engine Management", language)
        }
        window.isReleasedWhenClosed = false
        window.configureWorkspaceHeader(identifier: "miko.engines")
        appearanceUpdate = model.$appearance.removeDuplicates().sink { [weak window] mode in
            window?.appearance = CenterModel.appearanceOverride(for: mode)
        }
        window.installFrostedContent(NSHostingView(rootView: EngineManagementView(model: model)
            .frame(minWidth: 800, minHeight: 500)))
        super.init(window: window)
        window.delegate = self
        _ = window.setFrameUsingName("miko.engine-management")
        window.setFrameAutosaveName("miko.engine-management")
    }

    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        let keepAlive = self
        let closing = window
        let model = self.model
        model?.engineManagerClosed()
        model?.syncActivationPolicy(closing: closing)
        DispatchQueue.main.async { _ = keepAlive }
    }
}

private struct CenterFooter: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var syncHub: SyncHub
    init(model: CenterModel) { self.model = model; self.syncHub = model.syncHub }
    var body: some View {
        HStack(spacing: 9) {
            Circle().fill(model.devices.contains(where: \.running) ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
            Text(model.devices.isEmpty && !model.isEmptyDeviceLibrary
                 ? model.text("引擎状态未取得", "Engine status unavailable") : model.runningEngineSummary)
            let starting = model.devices.filter { $0.status.state == "starting" || model.isStartingDevice($0.id) }.count
            let tasks = TaskCatalog.activeCount(model.jobs)
            Button { model.openTasks() } label: {
                Label(tasks > 0 ? model.text("后台任务 · \(tasks)", "Tasks · \(tasks)") : model.text("后台任务", "Tasks"), systemImage: WbIcon.tasks)
            }
            .background(TaskButtonAnchor(model: model).allowsHitTesting(false))
            if starting > 0 { Text(model.text("\(starting) 个正在启动", "\(starting) starting")) }
            Spacer()
            Button { model.openFlowEditor() } label: {
                Label(model.text("自动化", "Workflows"), systemImage: "point.3.connected.trianglepath.dotted")
            }.help(model.text("我的流程、定时任务与执行记录", "Workflows, schedules and run history"))
            Button { model.showAllDevices() } label: {
                Label(model.text("引擎管理", "Engines"), systemImage: "square.3.layers.3d")
            }
            Button { model.openSyncPanel() } label: {
                Label(syncHub.session == nil ? model.text("同步器", "Synchronizer") : model.text("同步进行中", "Syncing"),
                      systemImage: "rectangle.on.rectangle")
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13)).foregroundStyle(WbColor.textSecondary)
        .padding(.horizontal, 24).frame(height: 46)
        .overlay(alignment: .top) { WbDivider() }
        .wbWindowSurface(ignoreSafeArea: false)
    }
}
