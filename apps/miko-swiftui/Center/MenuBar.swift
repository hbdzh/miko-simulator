// SPDX-License-Identifier: GPL-3.0-only
// Native integration for the device center: the menu bar (app/device/view/
// window/help), the Dock menu and the small CenterModel helpers those need.
// Every action goes through the existing CenterModel/palette actions, so the
// menus cannot drift from the window UI; the Device menu acts on the key
// window's device (a player window) or an explicitly named device submenu.

import AppKit
import Combine
import Foundation
import SwiftUI

/// What the menus need from the app delegate (window ownership stays there).
protocol CenterWindowPresenting: AnyObject {
    var centerWindow: NSWindow? { get }
    func showCenterWindow()
}

private struct CenterStatusPanel: View {
    @ObservedObject var model: CenterModel
    @ObservedObject var appWindows: AvoAppWindows
    @ObservedObject var syncHub: SyncHub
    let openCenter: () -> Void
    let openDevices: () -> Void
    let openApp: (AndroidApp, String) -> Void
    let wake: (String) -> Void
    let stop: (String) -> Void
    let synchronizer: () -> Void
    let settings: () -> Void
    let quit: () -> Void

    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var recent: [(app: AndroidApp, device: Device)] {
        model.recentPackages.prefix(5).compactMap { package in
            let available = model.devices.filter { device in
                model.lastInstalledApps[device.id]?.contains(where: { $0.package == package }) == true
            }
            guard let device = available.first(where: { $0.id == model.appPreferredDevices[package] }) ?? available.first,
                  let app = model.lastInstalledApps[device.id]?.first(where: { $0.package == package }) else { return nil }
            return (app, device)
        }
    }
    private var runningApps: [(app: AndroidApp, device: Device)] {
        Array(model.devices.flatMap { device in
            (model.lastInstalledApps[device.id] ?? []).compactMap { app in
                appWindows.hasWindow(device: device.id, package: app.package) ? (app, device) : nil
            }
        }.prefix(5))
    }
    private var devices: [Device] {
        Array(model.devices.sorted {
            if $0.running != $1.running { return $0.running }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("miko").font(.headline)
                    Text(model.connection.isOnline
                         ? model.runningEngineSummary
                         : t("后台未连接", "Disconnected"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: settings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless).help(t("设置", "Settings"))
            }
            if !runningApps.isEmpty {
                Divider()
                Text(t("正在运行", "Running Apps")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(runningApps.enumerated()), id: \.offset) { _, item in
                    Button { openApp(item.app, item.device.id) } label: {
                        HStack(spacing: 8) {
                            WbAppIcon(symbol: WbIcon.appEmpty, imagePath: item.app.icon, size: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.app.name).lineLimit(1)
                                Text(model.appInstanceLabel(item.device)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(t("显示", "Show")).font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Divider()
            Text(t("最近使用", "Recent Apps")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if recent.isEmpty {
                Text(t("打开应用后会显示在这里", "Apps you open will appear here"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(recent, id: \.app.package) { item in
                    let isOpening = appWindows.isOpening(device: item.device.id, package: item.app.package)
                    Button { openApp(item.app, item.device.id) } label: {
                        HStack(spacing: 8) {
                            WbAppIcon(symbol: WbIcon.appEmpty, imagePath: item.app.icon, size: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.app.name).lineLimit(1)
                                Text(model.appInstanceLabel(item.device)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if isOpening {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.mini)
                                    Text(t("启动中", "Starting")).font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(t("打开", "Open")).font(.caption).foregroundStyle(.secondary)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(model.busy.contains(item.device.id) || isOpening)
                }
            }
            Divider()
            Text(t("引擎与同步", "Engines & Sync")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if devices.isEmpty {
                Text(t("暂无引擎", "No engines")).foregroundStyle(.secondary)
            } else {
                ForEach(devices) { device in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Circle().fill(device.running ? (device.paused == true ? Color.orange : Color.green) : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                            Text(model.engineDisplayName(device)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(model.isStartingDevice(device.id) ? t("启动中", "Starting") : device.statusText(language: model.language))
                                .font(.caption).foregroundStyle(.secondary)
                            if model.isStartingDevice(device.id) {
                                Button(t("取消", "Cancel")) { stop(device.id) }.disabled(!model.canCancelStart(device.id))
                            } else if device.running {
                                if device.paused == true { Button(t("唤醒", "Wake")) { wake(device.id) } }
                                Button(t("停止", "Stop")) { stop(device.id) }.disabled(model.busy.contains(device.id))
                            }
                        }
                        if model.isStartingDevice(device.id), let progress = model.progress(for: device.id) {
                            WbProgressLine(text: progress, value: model.bootProgressFraction(for: device.id))
                        }
                    }
                }
                if model.devices.count > devices.count {
                    Button(t("查看全部引擎…", "View All Engines…"), action: openDevices).buttonStyle(.link)
                }
            }
            Button(action: synchronizer) {
                HStack {
                    Label(t("同步器", "Synchronizer"), systemImage: "rectangle.on.rectangle")
                    Spacer()
                    Text(syncHub.session == nil ? t("未开启", "Off") : t("同步中", "Syncing"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
                .buttonStyle(.borderless)
            Divider()
            HStack {
                Button(t("打开应用中心", "Open App Center"), action: openCenter)
                Spacer()
                Button(t("退出 miko", "Quit miko"), action: quit)
            }
        }
        .padding(14).frame(width: 320)
    }
}

/// Builds and validates the native menus. Owned by the app delegate; retained
/// for the life of the process.
final class CenterMenuController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private weak var model: CenterModel?
    private weak var presenter: CenterWindowPresenting?
    private var cancellables = Set<AnyCancellable>()
    private weak var deviceMenu: NSMenu?
    private weak var viewMenu: NSMenu?
    private weak var windowMenu: NSMenu?
    private weak var appearanceMenu: NSMenu?
    private var statusItem: NSStatusItem?
    private var statusPanel: MikoFloatingGlassPanel?
    private var statusHosting: NSHostingView<CenterStatusPanel>?
    private var statusGlobalMouseMonitor: Any?
    private var statusLocalMouseMonitor: Any?
    private var statusLocalKeyMonitor: Any?
    private var statusDeactivateObserver: NSObjectProtocol?
    private var loadingStatusApps = Set<String>()

    private enum DeviceCommand: Int {
        case open = 100
        case start
        case stop
        case restart
        case edit
        case delete
        case folderSync
        case tools
        case rootTools
        case installAPK
        case sendFile
        case screenshot
        case record
    }

    init(model: CenterModel, presenter: CenterWindowPresenting) {
        self.model = model
        self.presenter = presenter
        super.init()
        // Menu titles are localized, so a language switch rebuilds the menu bar.
        model.$language
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.install(); self?.updateStatusItemAppearance() }
            .store(in: &cancellables)
        model.$busy
            .combineLatest(model.avoAppWindows.$opening, model.avoAppWindows.$launchHUDNotice)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in self?.updateStatusItemAppearance() }
            .store(in: &cancellables)
    }

    deinit {
        removeStatusPopoverMonitors()
    }

    private func t(_ chinese: String, _ english: String) -> String {
        model?.text(chinese, english) ?? english
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button, let model else { return }
        let launching = model.devices.contains { model.isStartingDevice($0.id) }
            || !model.avoAppWindows.opening.isEmpty
            || model.avoAppWindows.launchHUDNotice != nil
        let symbol = launching ? "iphone.radiowaves.left.and.right" : "iphone"
        let tip = launching ? t("miko 模拟器 · 正在启动", "miko simulator · Starting") : t("miko 模拟器", "miko simulator")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = tip
    }

    // MARK: - Menu bar

    func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        updateStatusItemAppearance()
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let panel = MikoGlassPanelSurface.makeFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 260))
        if let model {
            let hosting = NSHostingView(rootView: CenterStatusPanel(model: model, appWindows: model.avoAppWindows, syncHub: model.syncHub,
                openCenter: { [weak self] in self?.closeStatusPopover(); DispatchQueue.main.async { self?.showCenter() } },
                openDevices: { [weak self] in self?.closeStatusPopover(); DispatchQueue.main.async { self?.model?.showAllDevices() } },
                openApp: { [weak self] app, id in self?.closeStatusPopover(); DispatchQueue.main.async { self?.model?.openSeparateAppWindow(app, device: id) } },
                wake: { [weak self] id in
                    self?.model?.call("avo.status", ["device": id, "hold_active": true]) { [weak self] result in
                        if case .failure(let error) = result { self?.model?.showError(error) }
                        self?.model?.refresh()
                    }
                },
                stop: { [weak self] id in self?.closeStatusPopover(); self?.model?.stop(id) },
                synchronizer: { [weak self] in self?.closeStatusPopover(); DispatchQueue.main.async { self?.model?.openSyncPanel() } },
                settings: { [weak self] in self?.closeStatusPopover(); DispatchQueue.main.async { self?.model?.present(.settings) } },
                quit: { [weak self] in self?.closeStatusPopover(); NSApp.terminate(nil) }))
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = NSColor.clear.cgColor
            panel.contentView = MikoGlassPanelSurface.makeBackdrop(content: hosting, cornerRadius: 18)
            statusHosting = hosting
        }
        statusPanel = panel
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if statusPanel?.isVisible == true { closeStatusPopover(); return }
        model?.refresh()
        for device in model?.devices.filter({ $0.running && $0.paused != true }) ?? [] { loadStatusApps(device: device.id) }
        guard let panel = statusPanel, let hosting = statusHosting else { return }
        panel.appearance = model?.windowAppearance
        hosting.layoutSubtreeIfNeeded()
        let size = NSSize(width: 320, height: max(120, hosting.fittingSize.height))
        if let buttonWindow = sender.window {
            let buttonRect = buttonWindow.convertToScreen(sender.convert(sender.bounds, to: nil))
            let visible = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            var x = buttonRect.midX - size.width / 2
            if let visible {
                x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
            }
            let y = buttonRect.minY - size.height - 6
            panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        } else {
            panel.setContentSize(size)
        }
        installStatusPopoverMonitors()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
    }

    func removeStatusItem() {
        closeStatusPopover()
        removeStatusPopoverMonitors()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    private func closeStatusPopover() {
        removeStatusPopoverMonitors()
        guard statusPanel?.isVisible == true else { return }
        statusPanel?.orderOut(nil)
    }

    private func installStatusPopoverMonitors() {
        removeStatusPopoverMonitors()
        statusGlobalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.closeStatusPopover()
        }
        statusLocalMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.statusPanel?.isVisible == true else { return event }
            let buttonWindow = self.statusItem?.button?.window
            if event.window !== self.statusPanel && event.window !== buttonWindow {
                self.closeStatusPopover()
            }
            return event
        }
        statusLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.statusPanel?.isVisible == true, event.window === self.statusPanel, event.keyCode == 53 else { return event }
            self.closeStatusPopover()
            return nil
        }
        statusDeactivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.closeStatusPopover()
        }
    }

    private func removeStatusPopoverMonitors() {
        if let statusGlobalMouseMonitor {
            NSEvent.removeMonitor(statusGlobalMouseMonitor)
            self.statusGlobalMouseMonitor = nil
        }
        if let statusLocalMouseMonitor {
            NSEvent.removeMonitor(statusLocalMouseMonitor)
            self.statusLocalMouseMonitor = nil
        }
        if let statusLocalKeyMonitor {
            NSEvent.removeMonitor(statusLocalKeyMonitor)
            self.statusLocalKeyMonitor = nil
        }
        if let statusDeactivateObserver {
            NotificationCenter.default.removeObserver(statusDeactivateObserver)
            self.statusDeactivateObserver = nil
        }
    }

    private func loadStatusApps(device id: String) {
        guard let model, loadingStatusApps.insert(id).inserted else { return }
        model.call("app.list", ["device": id]) { [weak self, weak model] result in
            guard let self, let model else { return }
            self.loadingStatusApps.remove(id)
            guard model.devices.contains(where: { $0.id == id && $0.running }) else { return }
            let apps = result.flatMap { value in Result { try model.decode(value, as: AppList.self).apps } }
            switch apps {
            case .success(let entries):
                model.rememberApps(entries, device: id)
            case .failure:
                break
            }

        }
    }

    /// Installs the complete main menu (also called again on language change).
    func install() {
        let mainMenu = NSMenu(title: "Main")
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        appMenuItem.submenu = buildAppMenu()

        let editItem = NSMenuItem()
        editItem.submenu = buildEditMenu()
        mainMenu.addItem(editItem)

        let deviceItem = NSMenuItem()
        let devices = buildDeviceMenu()
        deviceMenu = devices
        deviceItem.submenu = devices
        mainMenu.addItem(deviceItem)

        let viewItem = NSMenuItem()
        let view = buildViewMenu()
        viewMenu = view
        viewItem.submenu = view
        mainMenu.addItem(viewItem)

        let windowItem = NSMenuItem()
        let window = buildWindowMenu()
        windowMenu = window
        windowItem.submenu = window
        mainMenu.addItem(windowItem)

        let helpItem = NSMenuItem()
        let help = buildHelpMenu()
        helpItem.submenu = help
        mainMenu.addItem(helpItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String = "",
                          target: AnyObject? = nil, modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        // Standard editing/window commands must reach the first responder.
        let responderActions: Set<String> = ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:",
                                             "performMiniaturize:", "performZoom:", "performClose:", "toggleFullScreen:"]
        item.target = responderActions.contains(NSStringFromSelector(action)) ? target : (target ?? self)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        return item
    }

    private func buildAppMenu() -> NSMenu {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "miko simulator"
        let menu = NSMenu(title: appName)
        menu.addItem(menuItem(t("关于 miko 模拟器", "About miko simulator"),
                              #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp))
        menu.addItem(.separator())
        let services = NSMenu(title: t("服务", "Services"))
        let servicesItem = NSMenuItem(title: t("服务", "Services"), action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        menu.addItem(servicesItem)
        NSApp.servicesMenu = services
        menu.addItem(.separator())
        menu.addItem(menuItem(t("设置…", "Settings…"), #selector(openSettings), ","))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("隐藏 miko 模拟器", "Hide miko simulator"), #selector(NSApplication.hide(_:)), "h", target: NSApp))
        menu.addItem(menuItem(t("隐藏其他", "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h",
                              target: NSApp, modifiers: [.command, .option]))
        menu.addItem(menuItem(t("显示全部", "Show All"), #selector(NSApplication.unhideAllApplications(_:)), target: NSApp))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("退出 miko 模拟器", "Quit miko simulator"), #selector(NSApplication.terminate(_:)), "q", target: NSApp))
        return menu
    }

    /// Standard editing commands; the selectors travel the responder chain to
    /// the focused field, so text inputs keep their native shortcuts.
    private func buildEditMenu() -> NSMenu {
        let menu = NSMenu(title: t("编辑", "Edit"))
        menu.addItem(menuItem(t("撤销", "Undo"), Selector(("undo:")), "z", target: nil))
        menu.addItem(menuItem(t("重做", "Redo"), Selector(("redo:")), "z", target: nil, modifiers: [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("剪切", "Cut"), #selector(NSText.cut(_:)), "x", target: nil))
        menu.addItem(menuItem(t("拷贝", "Copy"), #selector(NSText.copy(_:)), "c", target: nil))
        menu.addItem(menuItem(t("粘贴", "Paste"), #selector(NSText.paste(_:)), "v", target: nil))
        menu.addItem(menuItem(t("全选", "Select All"), #selector(NSText.selectAll(_:)), "a", target: nil))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("选择多个引擎", "Select Multiple Engines"), #selector(selectMultipleEngines)))
        return menu
    }

    private func buildDeviceMenu() -> NSMenu {
        let menu = NSMenu(title: t("引擎", "Engine"))
        menu.delegate = self
        rebuildDeviceMenu(menu)
        return menu
    }

    /// The Device menu is rebuilt whenever it opens so it reflects the key
    /// window's device and the live device list.
    private func rebuildDeviceMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let model else { return }
        if let device = targetDevice() {
            let header = NSMenuItem(title: t("当前引擎：\(model.engineDisplayName(device))", "Current engine: \(model.engineDisplayName(device))"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            addDeviceCommands(to: menu, id: device.id)
            menu.addItem(.separator())
        }
        for device in model.devices {
            let entry = NSMenuItem(title: model.engineDisplayName(device), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: model.engineDisplayName(device))
            addDeviceCommands(to: submenu, id: device.id)
            entry.submenu = submenu
            menu.addItem(entry)
        }
        if !model.devices.isEmpty { menu.addItem(.separator()) }
        menu.addItem(menuItem(t("新建引擎…", "New Engine…"), #selector(newDeviceAction), "n"))
    }

    private func addDeviceCommands(to menu: NSMenu, id: String) {
        func add(_ title: String, _ command: DeviceCommand) {
            let item = deviceMenuItem(title, command, "")
            item.representedObject = id
            menu.addItem(item)
        }
        add(t("打开引擎窗口", "Open Engine Window"), .open)
        add(t("启动", "Start"), .start)
        add(t("停止", "Stop"), .stop)
        add(t("重启", "Restart"), .restart)
        menu.addItem(.separator())
        add(t("编辑引擎…", "Edit Engine…"), .edit)
        add(t("共享文件夹…", "Shared Folder…"), .folderSync)
        add(t("工具箱…", "Toolbox…"), .tools)
        add(t("Root 管理…", "Root Management…"), .rootTools)
        menu.addItem(.separator())
        add(t("安装应用…", "Install Apps…"), .installAPK)
        add(t("发送文件…", "Send File…"), .sendFile)
        add(t("截图", "Screenshot"), .screenshot)
        add(t("录屏", "Record Screen"), .record)
        menu.addItem(.separator())
        add(t("删除引擎…", "Delete Engine…"), .delete)
    }

    private func deviceMenuItem(_ title: String, _ command: DeviceCommand, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(deviceAction(_:)), keyEquivalent: key)
        item.tag = command.rawValue
        item.target = self
        if !key.isEmpty { item.keyEquivalentModifierMask = [.command] }
        return item
    }

    private func buildViewMenu() -> NSMenu {
        let menu = NSMenu(title: t("显示", "View"))
        menu.addItem(menuItem(t("命令面板…", "Command Palette…"), #selector(openPaletteAction), "k"))
        menu.addItem(menuItem(t("后台任务…", "Background Tasks…"), #selector(openTasksAction), "j"))
        menu.addItem(menuItem(t("自动化流程…", "Automation Workflows…"), #selector(openWorkflowsAction), "a", modifiers: [.command, .shift]))
        menu.addItem(menuItem(t("同步器…", "Synchronizer…"), #selector(openSynchronizerAction), "y", modifiers: [.command, .shift]))
        menu.addItem(menuItem(t("查找…", "Find…"), #selector(focusDeviceSearch), "f"))
        menu.addItem(menuItem(t("刷新引擎", "Refresh Engines"), #selector(refreshDevicesAction), "r"))
        menu.addItem(menuItem(t("在访达中查看截图", "Show Screenshots in Finder"), #selector(openScreenshotFolderAction)))
        menu.addItem(.separator())
        let appearanceTitle = t("外观", "Appearance")
        let appearance = NSMenu(title: appearanceTitle)
        appearance.delegate = self
        for (mode, title) in [(0, t("跟随系统", "System")), (1, t("浅色", "Light")), (2, t("深色", "Dark"))] {
            let item = menuItem(title, #selector(appearanceAction(_:)))
            item.tag = mode
            appearance.addItem(item)
        }
        let appearanceItem = NSMenuItem(title: appearanceTitle, action: nil, keyEquivalent: "")
        appearanceItem.submenu = appearance
        appearanceMenu = appearance
        menu.addItem(appearanceItem)
        menu.addItem(.separator())
        menu.addItem(menuItem(t("播放器控制条", "Player Controls"), #selector(togglePlayerControls), "\\"))
        menu.addItem(menuItem(t("显示/隐藏侧边栏", "Show/Hide Sidebar"), #selector(toggleSidebarAction), ""))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("进入全屏", "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f",
                              target: nil, modifiers: [.control, .command]))
        menu.addItem(.separator())
        for (tag, title) in [t("引擎列表", "Engine List"), t("引擎卡片", "Engine Cards")].enumerated() {
            let item = menuItem(title, #selector(changeEngineView(_:)))
            item.tag = tag
            menu.addItem(item)
        }
        return menu
    }

    private func buildWindowMenu() -> NSMenu {
        let menu = NSMenu(title: t("窗口", "Window"))
        menu.addItem(menuItem(t("打开应用中心", "Open App Center"), #selector(openCenterAction), "0"))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("最小化", "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m", target: nil))
        menu.addItem(menuItem(t("缩放", "Zoom"), #selector(NSWindow.performZoom(_:)), "", target: nil))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("关闭窗口", "Close Window"), #selector(NSWindow.performClose(_:)), "w", target: nil))
        menu.addItem(.separator())
        menu.addItem(menuItem(t("前置全部窗口", "Bring All to Front"),
                              #selector(NSApplication.arrangeInFront(_:)), target: NSApp))
        return menu
    }

    private func buildHelpMenu() -> NSMenu {
        let menu = NSMenu(title: t("帮助", "Help"))
        menu.addItem(menuItem(t("miko 模拟器文档", "miko simulator Documentation"), #selector(openDocumentation)))
        menu.addItem(menuItem(t("GitHub 仓库", "GitHub Repository"), #selector(openRepository)))
        menu.addItem(menuItem(t("报告问题…", "Report an Issue…"), #selector(openIssues)))
        return menu
    }

    // MARK: - Dock menu

    /// Right-click Dock menu: open the center, common actions and one entry per
    /// device (running devices first) that focuses or opens its window.
    func dockMenu() -> NSMenu? {
        guard let model else { return nil }
        let menu = NSMenu(title: t("miko 模拟器", "miko simulator"))
        menu.addItem(menuItem(t("打开应用中心", "Open App Center"), #selector(openCenterAction)))
        menu.addItem(menuItem(t("命令面板", "Command Palette"), #selector(openPaletteAction)))
        menu.addItem(menuItem(t("后台任务", "Background Tasks"), #selector(openTasksAction)))
        menu.addItem(menuItem(t("新建引擎", "New Engine"), #selector(newDeviceAction)))
        guard !model.devices.isEmpty else { return menu }
        menu.addItem(.separator())
        let ordered = model.devices.sorted { lhs, rhs in
            if lhs.running != rhs.running { return lhs.running }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        for device in ordered.prefix(6) {
            let title = (device.running ? "● " : "") + model.engineDisplayName(device)
            let item = NSMenuItem(title: title, action: #selector(openDockDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.id
            menu.addItem(item)
        }
        return menu
    }

    // MARK: - Key window context

    /// A focused Android window supplies its engine target.
    func targetDevice() -> Device? { targetDevice(for: NSApp.keyWindow) }

    /// The same rule with an explicit window, so the key-window mapping can be
    /// exercised without relying on the app being active.
    func targetDevice(for window: NSWindow?) -> Device? {
        guard let model else { return nil }
        if let window, let id = playerDeviceID(for: window) ?? model.avoAppWindows.deviceID(for: window) {
            return model.devices.first { $0.id == id }
        }
        return nil
    }

    /// The player window for `window`, when it is one.
    func player(for window: NSWindow?) -> GameWindowController? {
        guard let window else { return nil }
        return model?.players.first { $0.value.window === window }?.value
    }

    private func playerDeviceID(for window: NSWindow) -> String? {
        model?.players.first { $0.value.window === window }?.key
    }

    private func keyPlayer() -> GameWindowController? { player(for: NSApp.keyWindow) }

    private func showCenter() {
        presenter?.showCenterWindow()
    }

    /// A custom device panel is modal to the center, but must not disable
    /// commands for a separate player window that the user has focused.
    private var isCenterModalContext: Bool {
        guard let key = NSApp.keyWindow else { return NSApp.modalWindow != nil }
        return key.sheetParent != nil || key.attachedSheet != nil || model?.formBlocks(key) == true
    }

    // MARK: - Actions

    @objc private func openSettings() {
        guard !isCenterModalContext else { return }
        model?.runPaletteAction(.settings)
    }
    @objc private func openCenterAction() { showCenter() }
    @objc private func openPaletteAction() {
        guard !isCenterModalContext else { return }
        model?.openPalette(relativeTo: model?.visibleWindowOwner())
    }
    @objc private func openTasksAction() {
        guard !isCenterModalContext else { return }
        model?.openTasks(relativeTo: model?.visibleWindowOwner())
    }
    @objc private func openWorkflowsAction() {
        guard !isCenterModalContext else { return }
        model?.openFlowEditor()
    }
    @objc private func openSynchronizerAction() {
        guard !isCenterModalContext else { return }
        model?.openSyncPanel()
    }
    @objc private func newDeviceAction() {
        guard !isCenterModalContext else { return }
        model?.runPaletteAction(.newDevice)
    }
    @objc private func refreshDevicesAction() {
        guard !isCenterModalContext else { return }
        model?.refresh()
        model?.refreshJobs()
    }
    @objc private func openScreenshotFolderAction() { model?.openScreenshotFolder() }
    @objc private func focusDeviceSearch() {
        guard !isCenterModalContext else { return }
        guard let model else { return }
        if let engineWindow = model.engineManagementWindow?.window, NSApp.keyWindow === engineWindow {
            guard model.enginePage == nil, model.showingAllDevices else { return }
            model.engineSearchFocusRequest += 1
        } else if let library = model.centerWindow, NSApp.keyWindow === library {
            model.searchFocusRequest += 1
        }
    }
    @objc private func toggleSidebarAction() {
        if let player = keyPlayer() { player.toggleSidebarFromMenu() }
        else { model?.avoAppWindows.toggleSidebar(for: NSApp.keyWindow) }
    }
    @objc private func togglePlayerControls() {
        if let player = keyPlayer() { player.toggleControls() }
        else { model?.avoAppWindows.toggleControls(for: NSApp.keyWindow) }
    }
    @objc private func appearanceAction(_ sender: NSMenuItem) {
        guard !isCenterModalContext else { return }
        model?.setPreference("appearance", sender.tag)
    }
    @objc private func openDocumentation() {
        open(URL(string: "https://github.com/hbdzh/miko-simulator/tree/master/docs"))
    }
    @objc private func openRepository() {
        open(URL(string: "https://github.com/hbdzh/miko-simulator"))
    }
    @objc private func openIssues() {
        open(URL(string: "https://github.com/hbdzh/miko-simulator/issues/new"))
    }
    private func open(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    private func run(_ command: DeviceCommand, device: Device) {
        switch command {
        case .open:
            model?.focusOrOpenDeviceWindow(device.id)
        case .start:
            model?.runPaletteAction(.startDevice(device.id))
        case .stop:
            model?.runPaletteAction(.stopDevice(device.id))
        case .restart:
            model?.runPaletteAction(.restartDevice(device.id))
        case .edit:
            model?.runPaletteAction(.editDevice(device.id))
        case .delete:
            model?.runPaletteAction(.deleteDevice(device.id))
        case .folderSync:
            model?.runPaletteAction(.folderSync(device.id))
        case .tools:
            model?.runPaletteAction(.advancedTools(device.id))
        case .rootTools:
            model?.runPaletteAction(.rootTools(device.id))
        case .installAPK:
            model?.runPaletteAction(.installAPK(device.id))
        case .sendFile:
            model?.runPaletteAction(.sendFile(device.id))
        case .screenshot:
            model?.runPaletteAction(.screenshot(device.id))
        case .record:
            model?.runPaletteAction(.record(device.id))
        }
    }

    @objc private func deviceAction(_ sender: NSMenuItem) {
        guard !isCenterModalContext else { return }
        guard let command = DeviceCommand(rawValue: sender.tag),
              let id = sender.representedObject as? String,
              let device = model?.devices.first(where: { $0.id == id }) else { return }
        run(command, device: device)
    }

    @objc private func openDockDevice(_ sender: NSMenuItem) {
        guard !isCenterModalContext else { return }
        guard let id = sender.representedObject as? String else { return }
        model?.focusOrOpenDeviceWindow(id)
    }

    @objc private func selectMultipleEngines() { model?.engineMultiSelectionRequest += 1 }
    @objc private func changeEngineView(_ item: NSMenuItem) { model?.gridView = item.tag == 1 }

    // MARK: - Validation

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === deviceMenu { rebuildDeviceMenu(menu) }
        if menu === appearanceMenu {
            for entry in menu.items { entry.state = (model?.appearance == entry.tag) ? .on : .off }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let model else { return false }
        if item.action == #selector(openScreenshotFolderAction) {
            item.title = model.lastScreenshot == nil ? t("打开默认截图目录", "Open Default Screenshots Folder")
                : t("在访达中显示最近截图", "Show Last Screenshot in Finder")
            return true
        }
        if item.action == #selector(focusDeviceSearch) {
            guard !isCenterModalContext, let key = NSApp.keyWindow else { return false }
            if key === model.centerWindow { return !model.isEmptyDeviceLibrary }
            return key === model.engineManagementWindow?.window && model.showingAllDevices && model.enginePage == nil
        }
        if item.action == #selector(selectMultipleEngines) || item.action == #selector(changeEngineView(_:)) {
            if item.action == #selector(changeEngineView(_:)) { item.state = model.gridView == (item.tag == 1) ? .on : .off }
            guard let manager = model.engineManagementWindow?.window else { return false }
            return NSApp.keyWindow === manager && manager.attachedSheet == nil && model.showingAllDevices && model.enginePage == nil
        }
        if isCenterModalContext && (item.action == #selector(openSettings) ||
            item.action == #selector(newDeviceAction) || item.action == #selector(refreshDevicesAction) ||
            item.action == #selector(focusDeviceSearch) || item.action == #selector(deviceAction(_:)) ||
            item.action == #selector(appearanceAction(_:))) { return false }
        // Overlays stay behind a modal sheet; disabling them keeps the key
        // equivalent from opening a window the user cannot see.
        if item.action == #selector(openPaletteAction) || item.action == #selector(openTasksAction) || item.action == #selector(openSynchronizerAction) || item.action == #selector(openWorkflowsAction) {
            return !isCenterModalContext
        }
        if item.action == #selector(appearanceAction(_:)) { item.state = model.appearance == item.tag ? .on : .off; return true }
        if item.action == #selector(togglePlayerControls) {
            return keyPlayer() != nil || model.avoAppWindows.deviceID(for: NSApp.keyWindow) != nil
        }
        if item.action == #selector(toggleSidebarAction) {
            guard let visible = keyPlayer()?.sidebarVisible ?? model.avoAppWindows.sidebarVisible(for: NSApp.keyWindow) else { return false }
            item.title = visible ? t("隐藏侧边栏", "Hide Sidebar") : t("显示侧边栏", "Show Sidebar")
            return true
        }
        if item.action == #selector(deviceAction(_:)) {
            guard let command = DeviceCommand(rawValue: item.tag), let id = item.representedObject as? String,
                  let device = model.devices.first(where: { $0.id == id }) else { return false }
            switch command {
            case .open, .folderSync: return true
            case .start: return device.stopped
            case .stop: return !device.stopped
            case .restart: return device.running
            case .edit: return !model.busy.contains(id) && model.directEditLoadingID == nil
            case .delete: return device.stopped
            case .tools, .rootTools: return true
            case .installAPK: return (device.running || device.stopped) && !model.busy.contains(id)
            case .sendFile, .screenshot, .record: return device.running
            }
        }
        return true
    }
}
