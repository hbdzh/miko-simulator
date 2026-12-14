// SPDX-License-Identifier: GPL-3.0-only
// Command palette (⌘K): one entry per device action plus the center-wide
// actions, fuzzy-filtered and keyboard-navigable. The catalog and the matching
// are pure so they are unit-tested offline; PaletteView draws them.

import Foundation

/// Icon/grouping of an entry, mirroring the Slint palette's PaletteKind.
enum PaletteKind: Equatable {
    case device
    case application
    case action
    case setting
}

enum PaletteTool: Int, CaseIterable {
    case battery, gps, network, logcat, root, phone, clipboard, fingerprint, cameras
    case developer, microphone, recording, sensors, identity, sharedFolder

    func title(_ text: (String, String) -> String) -> String {
        switch self {
        case .battery: return text("电池", "Battery")
        case .gps: return "GPS"
        case .network: return text("网络", "Network")
        case .logcat: return "Logcat"
        case .root: return text("Root 管理", "Root")
        case .phone: return text("电话与短信", "Calls & SMS")
        case .clipboard: return text("剪贴板", "Clipboard")
        case .fingerprint: return text("指纹", "Fingerprint")
        case .cameras: return text("摄像头", "Cameras")
        case .developer: return text("开发者选项", "Developer options")
        case .microphone: return text("麦克风", "Microphone")
        case .recording: return text("视频录屏", "Screen recording")
        case .sensors: return text("传感器", "Sensors")
        case .identity: return text("引擎标识", "Engine identity")
        case .sharedFolder: return text("共享文件夹", "Shared folder")
        }
    }

    private var gpsAliases: [String] {
        ["定位", "位置", "地图", "location", "positioning", "map"]
    }

    var searchTerms: String {
        self == .gps ? gpsAliases.joined(separator: " ") : title { zh, en in zh + " " + en }
    }

    func matchesName(_ query: String) -> Bool {
        title { zh, _ in zh }.lowercased() == query || title { _, en in en }.lowercased() == query
            || (self == .gps && gpsAliases.contains(query))
    }
}

/// What running an entry does. Device ids are the daemon's device ids.
enum PaletteAction: Equatable {
    case openApp(package: String, engine: String)
    case openDevice(String)
    case startDevice(String)
    case stopDevice(String)
    case restartDevice(String)
    case editDevice(String)
    case deleteDevice(String)
    case folderSync(String)
    case advancedTools(String)
    case tool(PaletteTool)
    /// Opens the advanced-tools window on its Root tab (modules, certificates,
    /// build props, auto-grant) — the center's root command surface.
    case rootTools(String)
    case installAPK(String)
    case sendFile(String)
    case screenshot(String)
    case record(String)
    case newDevice
    case setupSDK
    case settings
    case toggleAppearance
    case tasks
    case openSynchronizer
    case engineManagement
    case systemStatus
    case imageManagement
    case workflows
    case flowSchedules
    case flowHistory
    case compatibility
}

struct PaletteEntry: Identifiable, Equatable {
    /// Stable identity for SwiftUI lists: kind + action.
    let id: String
    let kind: PaletteKind
    let title: String
    let subtitle: String
    /// Slint shows the matching shortcut here (⌘N, ⌘,); informational only.
    let keyboard: String
    let action: PaletteAction

    var section: PaletteKind {
        if kind == .application { return .application }
        switch action {
        case .openDevice, .startDevice, .stopDevice, .restartDevice, .editDevice, .deleteDevice,
             .folderSync, .advancedTools, .rootTools, .installAPK, .sendFile, .screenshot, .record:
            return .device
        default: return .action
        }
    }
}

/// The subset of a device the palette needs, so the catalog stays pure.
struct PaletteDevice: Equatable {
    enum State: Equatable {
        case running
        /// Stopped or crashed: safe to start, edit or delete.
        case stopped
        /// Starting, booting or stopping: only Stop is offered.
        case starting
        case busy
    }

    let id: String
    let name: String
    let state: State
    let android: String
    /// Displayed under a device entry ("Running", "Stopped", "Busy · in use by …").
    let status: String

    var isRunning: Bool { state == .running }
    var canStart: Bool { state == .stopped }
    var canStop: Bool { state == .running || state == .starting }
    var canConfigure: Bool { state == .stopped }
}

enum PaletteCatalog {
    /// Every entry for the current devices, in the Slint palette's order:
    /// devices first, then lifecycle/device actions, then settings.
    static func items(
        devices: [PaletteDevice],
        sdkReady: Bool,
        text: (String, String) -> String
    ) -> [PaletteEntry] {
        var entries: [PaletteEntry] = []
        func add(_ kind: PaletteKind, _ title: String, _ subtitle: String, _ keyboard: String, _ action: PaletteAction) {
            let key = "\(kind)-\(actionKey(action))"
            entries.append(PaletteEntry(id: key, kind: kind, title: title, subtitle: subtitle, keyboard: keyboard, action: action))
        }

        for device in devices {
            add(.device, text("打开 ", "Open ") + device.name, device.status, "", .openDevice(device.id))
        }
        add(.action, text("引擎管理", "Engine Management"), text("多开、批量操作、资源", "Instances, batch actions, resources"), "", .engineManagement)
        add(.action, text("系统镜像管理", "System Image Management"), text("下载或导入 Android 镜像", "Download or import Android images"), "", .imageManagement)
        add(.action, text("自动化流程", "Automation Workflows"), text("我的流程、工作流、流程编辑器、OCR、断点", "My workflows, editor, OCR and breakpoints"), "⇧⌘A", .workflows)
        add(.action, text("定时任务", "Schedules"), text("自动化预约、改期、立即执行", "Scheduled workflows, reschedule, run now"), "", .flowSchedules)
        add(.action, text("执行记录", "Run History"), text("自动化流程、报告、失败截图", "Workflow reports and failure screenshots"), "", .flowHistory)
        add(.setting, text("兼容性记录", "Compatibility Records"), text("应用诊断、兼容性、评价与备注", "App diagnostics, ratings and notes"), "", .compatibility)
        if !devices.isEmpty {
            for tool in PaletteTool.allCases {
                add(.action, tool.title(text), text("工具箱 · 选择目标引擎", "Toolbox · Choose target engine"), "", .tool(tool))
            }
        }
        add(.action, text("系统状态", "System Status"), text("Android 进程、内存、CPU", "Android processes, memory, CPU"), "", .systemStatus)
        if !sdkReady {
            add(.action, text("设置运行环境", "Set up runtime"),
                text("检查模拟器运行环境和镜像", "Check the simulator runtime and images"), "", .setupSDK)
        }
        add(.action, text("新建引擎", "New engine"), text("创建 Android 运行环境", "Create an Android runtime"), "⌘N", .newDevice)
        for device in devices {
            if device.canStop {
                add(.action, text("停止 ", "Stop ") + device.name, text("关闭 Android", "Shuts down Android"), "", .stopDevice(device.id))
            }
            if device.canStart {
                add(.action, text("启动 ", "Start ") + device.name, device.android, "", .startDevice(device.id))
            }
            if device.isRunning {
                add(.action, text("重启 ", "Restart ") + device.name, text("停止并重新启动引擎", "Stop and start the engine"), "", .restartDevice(device.id))
            }
            if device.canConfigure || device.isRunning {
                add(.action, text("引擎配置 ", "Engine settings ") + device.name, text("名称、内存、CPU、屏幕", "Name, RAM, CPU, screen"), "", .editDevice(device.id))
            }
            if device.canConfigure {
                add(.action, text("删除 ", "Delete ") + device.name, text("删除引擎及其数据", "Deletes the engine and its data"), "", .deleteDevice(device.id))
            }
            add(.action, text("共享文件夹 ", "Shared folder ") + device.name, text("查看 Mac 和 Android 的共享路径", "View the shared paths on Mac and Android"), "", .folderSync(device.id))
            add(.action, text("工具箱 ", "Toolbox ") + device.name, text("电池、GPS、网络、传感器", "Battery, GPS, network, sensors"), "", .advancedTools(device.id))
                add(.action, text("Root 工具 ", "Root tools ") + device.name, text("模块、证书、系统属性、自动授权", "Modules, certificates, build props, auto-grant"), "", .rootTools(device.id))
            if device.canStart || device.isRunning {
                add(.action, text("安装应用 ", "Install apps ") + device.name, text("选择安装包，按需启动引擎", "Choose packages and start the engine if needed"), "", .installAPK(device.id))
            }
            if device.isRunning {
                add(.action, text("发送文件 ", "Send file ") + device.name, text("复制文件到设备下载目录", "Copy a file to the device's Download folder"), "", .sendFile(device.id))
                add(.action, text("截图 ", "Screenshot ") + device.name, text("保存当前设备画面", "Save the current device screen"), "", .screenshot(device.id))
                add(.action, text("录制引擎画面 ", "Record engine screen ") + device.name, text("开始或停止录屏", "Start or stop recording"), "", .record(device.id))
            }
        }
        add(.action, text("后台任务", "Background tasks"), text("查看进度或取消正在运行的任务", "See progress or cancel running tasks"), "", .tasks)
        add(.action, text("同步器", "Synchronizer"), text("多开方案、多开监控、主控与跟随端输入", "Multi-engine presets, live previews and synchronized input"), "⇧⌘Y", .openSynchronizer)
        add(.setting, text("设置", "Settings"), text("SDK、存储、智能体、关于", "SDK, storage, agents, about"), "⌘,", .settings)
        return entries
    }

    /// Stable key for an action, without Swift reflection.
    static func actionKey(_ action: PaletteAction) -> String {
        switch action {
        case .openApp(let package, let engine): return "app:\(engine):\(package)"
        case .openDevice(let id): return "open:\(id)"
        case .startDevice(let id): return "start:\(id)"
        case .stopDevice(let id): return "stop:\(id)"
        case .restartDevice(let id): return "restart:\(id)"
        case .editDevice(let id): return "edit:\(id)"
        case .deleteDevice(let id): return "delete:\(id)"
        case .folderSync(let id): return "folderSync:\(id)"
        case .advancedTools(let id): return "advanced:\(id)"
        case .tool(let tool): return "tool:\(tool.rawValue)"
        case .rootTools(let id): return "root:\(id)"
        case .installAPK(let id): return "install:\(id)"
        case .sendFile(let id): return "send:\(id)"
        case .screenshot(let id): return "screenshot:\(id)"
        case .record(let id): return "record:\(id)"
        case .newDevice: return "new"
        case .setupSDK: return "setup"
        case .settings: return "settings"
        case .toggleAppearance: return "appearance"
        case .tasks: return "tasks"
        case .openSynchronizer: return "synchronizer"
        case .engineManagement: return "engines"
        case .systemStatus: return "system-status"
        case .imageManagement: return "images"
        case .workflows: return "workflows"
        case .flowSchedules: return "flow-schedules"
        case .flowHistory: return "flow-history"
        case .compatibility: return "compatibility"
        }
    }

    /// Letters of `query` appear in `text` in order, case-insensitively
    /// (same fuzzy rule as the Slint palette: "nd" matches "New device").
    static func matches(text: String, query: String) -> Bool {
        let queryCharacters = query.lowercased().filter { !$0.isWhitespace }
        guard !queryCharacters.isEmpty else { return true }
        var remaining = Substring(text.lowercased())
        for character in queryCharacters {
            guard let index = remaining.firstIndex(of: character) else { return false }
            remaining = remaining[remaining.index(after: index)...]
        }
        return true
    }

    /// Exact tool matches keep only precise results. Other queries retain
    /// the catalog order within each match rank.
    static func filter(_ entries: [PaletteEntry], query: String) -> [PaletteEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return entries }
        func rank(_ entry: PaletteEntry) -> Int {
            let title = entry.title.lowercased()
            if title == trimmed { return 0 }
            if case .tool(let tool) = entry.action, tool.matchesName(trimmed) { return 0 }
            return title.contains(trimmed) ? 1 : 2
        }
        let exactTool = entries.contains { entry in
            if case .tool = entry.action { return rank(entry) == 0 }
            return false
        }
        return entries.enumerated()
            .filter { _, entry in
                if case .deleteDevice = entry.action,
                   !trimmed.hasPrefix("delete"), !trimmed.hasPrefix("删除") { return false }
                if exactTool { return rank(entry) < 2 }
                if case .tool(let tool) = entry.action {
                    return matches(text: entry.title, query: trimmed) || matches(text: tool.searchTerms, query: trimmed)
                }
                return matches(text: entry.title, query: trimmed) || matches(text: entry.subtitle, query: trimmed)
            }
            .sorted { lhs, rhs in
                let left = rank(lhs.element), right = rank(rhs.element)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// Clamped selection after one arrow key; 0 for an empty list.
    static func move(selection: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(selection + delta, 0), count - 1)
    }
}
