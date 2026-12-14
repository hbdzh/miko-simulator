// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CompatibilityRecord: Identifiable, Codable {
    let id: UUID
    let name: String
    let package: String
    let engine: String
    let version: String
    let api: String
    let date: Date
    let rating: Int
    let note: String
    let details: String

    static func ratings(_ model: CenterModel) -> [String] {
        [model.text("未评估", "Not rated"), model.text("运行正常", "Works"),
         model.text("部分可用", "Partial"), model.text("无法运行", "Does not run")]
    }

    static func read(_ file: URL) throws -> [Self] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: file))
    }


}

struct CompatibilityLibrary: View {
    @ObservedObject var model: CenterModel
    let file: URL
    @Environment(\.dismiss) private var dismiss
    @State private var items: [CompatibilityRecord] = []
    @State private var query = ""
    @State private var filter = -1
    @State private var error = ""
    @State private var removing: CompatibilityRecord?
    private var matches: [CompatibilityRecord] {
        items.filter { item in
            (filter == -1 || item.rating == filter) && (query.isEmpty ||
                [item.name, item.package, item.engine, item.version, item.note].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        let labels = CompatibilityRecord.ratings(model)
        VStack(alignment: .leading, spacing: 14) {
            Text(model.text("本地兼容性记录", "Local Compatibility Records")).font(.title2.bold())
            HStack {
                TextField(model.text("搜索应用、包名、版本或备注", "Search apps, packages, versions or notes"), text: $query)
                Picker(model.text("结果", "Result"), selection: $filter) {
                    Text(model.text("全部", "All")).tag(-1)
                    ForEach(labels.indices, id: \.self) { i in Text(labels[i]).tag(i) }
                }.labelsHidden().fixedSize()
            }
            if !error.isEmpty { Text(error).foregroundStyle(WbColor.negative) }
            List(matches) { item in
                DisclosureGroup {
                    Text(item.details).textSelection(.enabled).font(.callout)
                    if !item.note.isEmpty { Text(item.note).textSelection(.enabled) }
                    Button(model.text("删除记录…", "Delete Record…"), role: .destructive) { removing = item }
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name + " · " + item.version).fontWeight(.medium)
                            Text(item.engine + " · API " + item.api + " · " + item.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if labels.indices.contains(item.rating) { Text(labels[item.rating]) }
                    }.padding(.vertical, 4)
                }
            }
            .overlay {
                if matches.isEmpty && error.isEmpty {
                    Text(items.isEmpty
                         ? model.text("在应用菜单中选择「兼容性诊断」，完成后保存记录。", "Run a compatibility check from an app menu and save the result.")
                         : model.text("没有匹配的记录", "No matching records")).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(model.text("记录仅保存在此 Mac 上。", "Records stay on this Mac.")).foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button(model.text("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 520, height: 400).padding(22)
        .onChange(of: model.libraryRevision, initial: true) { _, _ in
            do { items = try CompatibilityRecord.read(file) }
            catch { self.error = error.localizedDescription }
        }
        .alert(item: $removing) { item in
            Alert(title: Text(model.text("删除这条记录？", "Delete this record?")), message: Text(item.name),
                  primaryButton: .destructive(Text(model.text("删除", "Delete"))) {
                      model.call("compatibility.delete", ["id": item.id.uuidString]) { result in
                          switch result {
                          case .success: items.removeAll { $0.id == item.id }
                          case .failure(let error): self.error = model.readable(error)
                          }
                      }
                  }, secondaryButton: .cancel(Text(model.text("取消", "Cancel"))))
        }
    }
}

private struct LibraryApp: Identifiable {
    let app: AndroidApp
    let devices: [Device]
    var id: String { app.package }
}

struct AppInstallationProgress {
    let device: String
    let title: String
    let detail: String
    let fraction: Double?
}

struct InstallationStatusView: View {
    let status: AppInstallationProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(status.title).font(.headline).lineLimit(2)
                Spacer(minLength: 12)
                if let fraction = status.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Text(status.detail).font(.caption).foregroundStyle(.secondary)
            AvoSlimProgressBar(value: status.fraction)
                .accessibilityLabel(status.title)
        }
        .frame(maxWidth: 420)
        .padding(16)
        .modifier(WbCardMaterial(radius: 12))
        .padding(.bottom, 8)
    }
}

struct AppLibraryView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var appWindows: AvoAppWindows
    @Binding var section: AppLibrarySection
    @Binding var query: String
    @State private var selectedApp: LibraryApp?
    @State private var searchVisible = false
    @State private var sortAllByRecent = false
    @State private var sortRecentByRecent = true
    private var sortByRecent: Binding<Bool> { section == .recent ? $sortRecentByRecent : $sortAllByRecent }
    @State private var checkingEngines = Set<String>()
    init(model: CenterModel, section: Binding<AppLibrarySection>, query: Binding<String>) {
        self.model = model
        self.appWindows = model.avoAppWindows
        self._section = section
        self._query = query
    }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var entries: [LibraryApp] {
        let term = searchTerm
        var grouped: [String: (AndroidApp, [Device])] = [:]
        for device in model.devices {
            for app in model.lastInstalledApps[device.id] ?? [] {
                if grouped[app.package] == nil { grouped[app.package] = (app, []) }
                grouped[app.package]?.1.append(device)
            }
        }
        var result = grouped.values.map { LibraryApp(app: $0.0, devices: $0.1) }
        if section == .favorites { result.removeAll { !model.favoritePackages.contains($0.id) } }
        if section == .recent { result.removeAll { !model.recentPackages.contains($0.id) } }
        if !term.isEmpty {
            result.removeAll { !$0.app.name.localizedCaseInsensitiveContains(term) && !$0.id.localizedCaseInsensitiveContains(term) }
        }
        if sortByRecent.wrappedValue {
            result.sort {
                let left = model.recentPackages.firstIndex(of: $0.id) ?? .max
                let right = model.recentPackages.firstIndex(of: $1.id) ?? .max
                return left == right ? $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending : left < right
            }
        } else { result.sort { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending } }
        return result
    }
    private func target(_ entry: LibraryApp) -> Device? {
        entry.devices.first { $0.id == model.appPreferredDevices[entry.id] } ?? entry.devices.first
    }
    var body: some View {
        let apps = entries
        VStack(spacing: 0) {
            WorkspaceTitlebar { libraryHeader(count: apps.count) }
            VStack(alignment: .leading, spacing: 0) {
                libraryTabs(hasApps: !apps.isEmpty).padding(.bottom, 20)
                if let progress = model.appInstallation {
                    InstallationStatusView(status: progress).frame(maxWidth: .infinity, maxHeight: apps.isEmpty ? .infinity : nil)
                }
                if !apps.isEmpty {
                    GeometryReader { viewport in
                        let single = apps.count == 1 && section == .all && searchTerm.isEmpty
                        let columns = single || viewport.size.width < 752 ? 1 : 2
                        let cellWidth = (viewport.size.width - (columns == 2 ? 16 : 0)) / CGFloat(columns)
                        let height = single
                            ? min(max(220, cellWidth / 2.22), max(220, viewport.size.height - 4))
                            : max(158, cellWidth / 2.45)
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 16), count: columns),
                                      alignment: .leading, spacing: 16) {
                                ForEach(apps) { entry in
                                    appCard(entry, single: single, height: height)
                                }
                            }
                        }
                    }
                } else if model.appInstallation == nil {
                    emptyState
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $selectedApp) { entry in
            AppLibraryDetail(model: model, entry: entry) { selectedApp = nil }
                .frame(minWidth: 600, minHeight: 480)
                .wbWindowSurface()
                .tint(WbColor.accent)
        }
        .onChange(of: section) { selectedApp = nil }
    }

    private func libraryHeader(count: Int) -> some View {
        let total = Set(model.devices.flatMap { model.lastInstalledApps[$0.id]?.map(\.package) ?? [] }).count
        let summary = section == .all && searchTerm.isEmpty ? model.text("\(count) 个应用", count == 1 ? "1 app" : "\(count) apps") : model.text("\(count) 项 · 共 \(total) 个应用", "\(count) of \(total) apps")
        return WbWindowHeader(title: model.text("应用库", "App Library"),
                       detail: summary) {
            HStack(spacing: 12) {
                if searchVisible || !query.isEmpty {
                    NativeSearchField(text: $query, placeholder: model.text("搜索应用", "Search apps"),
                                      identifier: "app-library-search", focusRequest: model.searchFocusRequest,
                                      focusOnMount: true, canFocus: { NSApp.keyWindow === model.centerWindow })
                        .frame(width: 164, height: 28)
                    Button { query = ""; searchVisible = false } label: {
                        Image(systemName: "xmark.circle").frame(width: 28, height: 28).contentShape(Rectangle())
                    }.help(model.text("关闭搜索", "Close Search"))
                } else {
                    Button { searchVisible = true } label: { Image(systemName: "magnifyingglass").frame(width: 28, height: 28).contentShape(Rectangle()) }
                        .accessibilityLabel(model.text("搜索应用", "Search apps"))
                }
                installButton
                Button { model.present(.settings) } label: { Image(systemName: "gearshape").frame(width: 28, height: 28).contentShape(Rectangle()) }
                    .accessibilityLabel(model.text("设置", "Settings"))
            }
            .buttonStyle(.plain)
        }
        .onChange(of: model.searchFocusRequest) {
            if NSApp.keyWindow === model.centerWindow { searchVisible = true }
        }
    }

    private func libraryTabs(hasApps: Bool) -> some View {
        HStack(spacing: 18) {
            libraryTab(.all, model.text("全部", "All"))
            libraryTab(.favorites, model.text("收藏", "Favorites"))
            libraryTab(.recent, model.text("最近使用", "Recent"))
            Spacer()
            if !checkingEngines.isEmpty && hasApps {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(model.text("正在读取应用", "Loading apps"))
            }
            Menu {
                refreshMenu
                sortMenu
                Divider()
                Button(model.text("兼容性记录…", "Compatibility Records…")) { model.showCompatibilityRecords() }

            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(model.text("应用库选项", "Library Options"))
            .help(model.text("刷新、排序与兼容性记录", "Refresh, sort and view compatibility records"))
        }
        .overlay(alignment: .bottom) { WbDivider().allowsHitTesting(false) }
    }

    private func libraryTab(_ value: AppLibrarySection, _ title: String) -> some View {
        WbTextTab(title: title, selected: section == value) {
            selectSection(value)
        }
    }

    private func selectSection(_ value: AppLibrarySection) {
        section = value
        model.appLibrarySection = value
    }

    @ViewBuilder private var refreshMenu: some View {
        if !model.devices.isEmpty {
            Menu {
                ForEach(model.devices) { engine in
                    Button {
                        checkApps(on: engine)
                    } label: {
                        Label(catalogLabel(engine), systemImage: engine.running ? "arrow.clockwise" : "play")
                    }.disabled(model.busy.contains(engine.id) || checkingEngines.contains(engine.id))
                }
            } label: {
                Label(model.text("刷新应用列表", "Refresh App List"), systemImage: "arrow.clockwise")
            }
            .menuStyle(.borderlessButton).tint(WbColor.textSecondary).fixedSize().font(.caption)
            .help(model.text("补查或刷新引擎应用", "Check or refresh engine apps"))
        }
    }

    @ViewBuilder private var installButton: some View {
        if !model.devices.isEmpty {
            Button { model.chooseAppPackages() } label: {
                Label(model.text("安装应用", "Install Apps"), systemImage: "plus")
            }
            .buttonStyle(WbPillButtonStyle())
            .disabled(model.installingAppPackages).fixedSize()
        }
    }

    private func catalogLabel(_ engine: Device) -> String {
        let name = model.engineDisplayName(engine)
        if checkingEngines.contains(engine.id) { return model.text("\(name) · 正在读取…", "\(name) · Checking…") }
        let cached = model.lastInstalledApps[engine.id] != nil
        if !engine.running {
            return cached
                ? model.text("\(name) · 缓存，启动并刷新", "\(name) · Cached, start and refresh")
                : model.text("\(name) · 启动并读取应用", "\(name) · Start and load apps")
        }
        return cached ? model.text("\(name) · 刷新", "\(name) · Refresh") : model.text("\(name) · 读取应用", "\(name) · Load apps")
    }

    private func checkApps(on engine: Device) {
        checkingEngines.insert(engine.id)
        func fetch() {
            model.reloadLibraryApps(device: engine.id) { result in
                checkingEngines.remove(engine.id)
                switch result {
                case .success:
                    let name = model.engineDisplayName(engine)
                    let count = model.lastInstalledApps[engine.id]?.count ?? 0
                    model.showToast(model.text("已刷新「\(name)」，共 \(count) 个应用。", "\(name) refreshed · \(count) apps"))
                case .failure(let error): model.showError(error)
                }
            }
        }
        if engine.running { fetch() }
        else {
            model.start(engine.id, batchCompletion: { result in
                switch result {
                case .success: fetch()
                case .failure(let error):
                    checkingEngines.remove(engine.id)
                    model.showError(error)
                }
            })
        }
    }

    private var sortMenu: some View {
        Menu {
            Button { sortByRecent.wrappedValue = false } label: {
                if !sortByRecent.wrappedValue { Label(model.text("名称", "Name"), systemImage: "checkmark") }
                else { Text(model.text("名称", "Name")) }
            }
            Button { sortByRecent.wrappedValue = true } label: {
                if sortByRecent.wrappedValue { Label(model.text("最近使用", "Recent"), systemImage: "checkmark") }
                else { Text(model.text("最近使用", "Recent")) }
            }
        } label: {
            Label(model.text("排序", "Sort"), systemImage: "arrow.up.arrow.down")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }.menuStyle(.borderlessButton).tint(WbColor.textSecondary).fixedSize()
            .help(model.text("应用排序", "Sort apps"))
    }

    private var unreadEngines: [Device] { model.devices.filter { model.lastInstalledApps[$0.id] == nil } }
    private var catalogIncomplete: Bool { !unreadEngines.isEmpty }

    private var emptyTitle: String {
        if !searchTerm.isEmpty {
            switch section {
            case .favorites: return model.text("收藏中没有匹配的应用", "No matches in Favorites")
            case .recent: return model.text("最近使用中没有匹配的应用", "No matches in Recent")
            default: return model.text("没有找到匹配的应用", "No matching apps")
            }
        }
        switch section {
        case .favorites: return model.text("还没有收藏的应用", "No favorite apps yet")
        case .recent: return model.text("还没有最近使用的应用", "No recent apps yet")
        default: return catalogIncomplete ? model.text("添加应用到应用库", "Add apps to your library")
                                          : model.text("还没有安装应用", "No apps installed yet")
        }
    }

    private var emptyHint: String {
        if !searchTerm.isEmpty {
            return catalogIncomplete && section == .all
                ? model.text("部分引擎尚未读取，刷新后可搜索其中的应用。", "Refresh unloaded engines to include their apps in search.")
                : model.text("试试其他应用名称或包名。", "Try another app name or package name.")
        }
        switch section {
        case .favorites: return model.text("在应用卡片的「更多」菜单中选择「收藏」。", "Choose Favorite from an app card’s More menu.")
        case .recent: return model.text("打开过的应用会按使用时间显示在这里。", "Apps you open will appear here.")
        default: return model.text("选择或拖入 APK、XAPK、APKM 或 APKS 安装包。安装时会按需启动引擎。",
                                   "Choose or drop APK, XAPK, APKM or APKS files. The engine starts automatically if needed.")
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.devices.isEmpty {
            VStack(spacing: 12) {
                if model.isEmptyDeviceLibrary {
                    Text(model.text("创建引擎后即可安装应用", "Create an engine to install apps")).font(.headline)
                    Button(model.text("新建引擎…", "New Engine…"), action: model.openFirstEngineSetup)
                        .buttonStyle(WbPillButtonStyle(prominent: true))
                } else if !model.deviceListLoading,
                          model.deviceListError != nil || model.connectionNeedsRetry {
                    Text(model.text("无法读取引擎列表", "Could Not Load Engines")).font(.headline)
                    if let error = model.deviceListError {
                        Text(error).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    Button(model.text("重新读取引擎", "Retry Loading Engines"), action: model.retryDeviceList)
                } else {
                    ProgressView(model.text("正在读取引擎…", "Loading engines…"))
                        .controlSize(.small)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyCatalog
        }
    }

    private var emptyCatalog: some View {
        VStack(spacing: 12) {
            if !checkingEngines.isEmpty {
                ProgressView(model.text("正在读取应用…", "Loading apps…")).controlSize(.small)
            } else {
                let symbol = section == .favorites ? "star" : section == .recent ? "clock" : "square.grid.2x2"
                Image(systemName: searchTerm.isEmpty ? symbol : "magnifyingglass")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(WbColor.accentText)
                    .frame(width: 58, height: 58)
                    .background(WbColor.accentContainer, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityHidden(true)
                Text(emptyTitle).font(.system(size: 16, weight: .semibold))
                Text(emptyHint).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 360)
                HStack(spacing: 12) {
                    if !searchTerm.isEmpty {
                        if section != .all {
                            Button(model.text("搜索全部应用", "Search All Apps")) { selectSection(.all) }
                                .buttonStyle(WbPillButtonStyle(prominent: true))
                        }
                        Button(model.text("清除搜索", "Clear Search")) { query = "" }
                            .buttonStyle(WbPillButtonStyle(prominent: section == .all))
                    } else if section != .all {
                        Button(model.text("浏览全部应用", "Browse All Apps")) { selectSection(.all) }
                            .buttonStyle(WbPillButtonStyle(prominent: true))
                    } else {
                        Button(model.text("安装应用", "Install Apps"), systemImage: "plus") { model.chooseAppPackages() }
                            .buttonStyle(WbPillButtonStyle(prominent: true))
                    }
                }.padding(.top, 6)
                if section == .all && catalogIncomplete {
                    if unreadEngines.count == 1, let engine = unreadEngines.first {
                        Button(catalogLabel(engine)) { checkApps(on: engine) }
                            .buttonStyle(.link).disabled(model.busy.contains(engine.id))
                    } else { refreshMenu }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 24)
    }

    @ViewBuilder private func appCard(_ entry: LibraryApp, single: Bool, height: CGFloat) -> some View {
        if let device = target(entry) {
            let opening = appWindows.isOpening(device: device.id, package: entry.id)
            let engineStarting = model.isStartingDevice(device.id)
            let running = appWindows.hasWindow(device: device.id, package: entry.id)
            let otherWindows = entry.devices.filter {
                $0.id != device.id && appWindows.hasWindow(device: $0.id, package: entry.id)
            }
            ZStack(alignment: .topTrailing) {
                GeometryReader { size in
                    ZStack(alignment: .leading) {
                        bannerArt(entry.app, size: size.size)
                        LinearGradient(colors: [.black.opacity(0.60), .black.opacity(0.34), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                        VStack(alignment: .leading, spacing: single ? 10 : 6) {
                            Text(entry.app.name)
                                .font(.system(size: single ? 39 : 24, weight: .semibold, design: .serif))
                                .lineLimit(2).minimumScaleFactor(0.8).help(entry.app.name)
                            let name = model.engineDisplayName(device)
                            Text(entry.devices.count > 1 ? model.text("\(name) · 共 \(entry.devices.count) 个分身", "\(name) · \(entry.devices.count) instances") : name)
                                .font(.callout).lineLimit(1).truncationMode(.middle).help(name)
                            if otherWindows.count == 1, let engine = otherWindows.first {
                                Button(model.text("返回 ", "Return to ") + model.engineDisplayName(engine)) {
                                    model.openSeparateAppWindow(entry.app, device: engine.id)
                                }.lineLimit(1).help(model.engineDisplayName(engine))
                            } else if otherWindows.count > 1 {
                                Menu(model.text("返回其他分身", "Return to Other Instance")) {
                                    ForEach(otherWindows) { engine in
                                        Button(model.engineDisplayName(engine)) { model.openSeparateAppWindow(entry.app, device: engine.id) }
                                    }
                                }.fixedSize()
                            }
                            let blocked = opening || (!running && model.busy.contains(device.id))
                            Button { model.openSeparateAppWindow(entry.app, device: device.id) } label: {
                                Group {
                                    if opening {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.mini).colorScheme(.dark)
                                            Text(model.text("正在启动", "Starting"))
                                        }
                                    } else {
                                        Label(running ? model.text("返回窗口", "Return to Window") : model.text("启动", "Launch"),
                                              systemImage: running ? "macwindow" : "play.fill")
                                    }
                                }
                                    .font(.system(size: single ? 15 : 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, single ? 17 : 12).padding(.vertical, 6)
                                    .background(single ? WbColor.accent.opacity(blocked ? 0.86 : 1) : .black.opacity(blocked ? 0.36 : 0.28),
                                                in: RoundedRectangle(cornerRadius: WbRadius.sm))
                                    .overlay(RoundedRectangle(cornerRadius: WbRadius.sm).strokeBorder(.white.opacity(single ? 0.24 : 0.8)))
                            }
                            .buttonStyle(.plain)
                            .disabled(blocked)
                            .padding(.top, single ? 9 : 4)
                            if opening || engineStarting {
                                let statusText = model.progress(for: device.id)
                                    ?? (opening ? model.text("正在准备应用窗口…", "Preparing app window…")
                                                : model.text("正在启动引擎…", "Starting the engine…"))
                                let fraction = model.bootProgressFraction(for: device.id)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(statusText)
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)
                                    AvoSlimProgressBar(value: fraction,
                                                       trackColor: .white.opacity(0.24),
                                                       fillColor: .white)
                                        .frame(maxWidth: single ? 240 : 196)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.leading, single ? 36 : 22)
                        .frame(maxWidth: size.size.width * 0.63, alignment: .leading)
                    }
                }
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: WbRadius.lg))
                .contentShape(RoundedRectangle(cornerRadius: WbRadius.lg))
                Menu { appActions(entry) } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.white)
                .frame(width: 32, height: 28)
                .background(.black.opacity(0.5), in: Capsule())
                .contentShape(Capsule())
                .help(model.text("分身、键位映射、诊断与收藏", "Instances, key mapping, diagnostics and favorites"))
                .accessibilityLabel(model.text("\(entry.app.name)的更多操作", "More actions for \(entry.app.name)"))
                .padding(8)
            }
            .contextMenu { appActions(entry) }
        }
    }

    @ViewBuilder private func bannerArt(_ app: AndroidApp, size: CGSize) -> some View {
        if let path = app.banner, let image = WbImageCache.image(atPath: path) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                .frame(width: size.width, height: size.height).clipped()
        } else {
            ZStack(alignment: .trailing) {
                (WbImageCache.coverTint(atPath: app.icon) ?? WbColor.accent)
                    .overlay(.black.opacity(0.28))
                WbAppIcon(symbol: WbIcon.appEmpty, imagePath: app.icon, size: min(108, size.height * 0.68, size.width * 0.26))
                    .padding(.trailing, size.width * 0.08)
            }
        }
    }

    @ViewBuilder private func appActions(_ entry: LibraryApp) -> some View {
        if let device = target(entry) {
            Section(model.text("应用", "App")) {
                Button(model.text("管理应用与分身…", "Manage App & Instances…")) { selectedApp = entry }
                Button(model.favoritePackages.contains(entry.id) ? model.text("取消收藏", "Remove Favorite") : model.text("收藏", "Favorite")) { model.toggleFavorite(entry.id) }
            }
            Section(model.text("打开分身", "Open Instance")) {
                AppInstanceButton(model: model, windows: appWindows, app: entry.app, engine: device,
                                  destination: entry.devices.count > 1 ? model.text("默认 · ", "Default · ") + model.engineDisplayName(device) : model.engineDisplayName(device))
                ForEach(entry.devices.filter { $0.id != device.id }) { engine in
                    AppInstanceButton(model: model, windows: appWindows, app: entry.app, engine: engine,
                                      destination: model.engineDisplayName(engine))
                }
            }
            Section(model.engineDisplayName(device)) {
                model.instanceActions(entry, engine: device)
                Button(model.text("新建分身", "New Instance")) { model.createAppInstance(entry.app, source: device) }
                    .disabled(model.creatingAppInstance)
            }
        }
    }

}

private extension CenterModel {
    @ViewBuilder func instanceActions(_ entry: LibraryApp, engine: Device) -> some View {
        Button(engine.running ? self.text("兼容性诊断…", "Compatibility Check…") : self.text("兼容性诊断（需启动引擎）", "Compatibility Check (start engine first)")) { self.diagnoseApp(entry.app, device: engine) }
            .disabled(!engine.running)
        Button(self.text("键位映射…", "Key Mapping…")) { self.avoAppWindows.openMapping(entry.app, device: engine.id) }
        Button(self.text("显示 Mac 应用入口", "Show Mac App Shortcut")) {
            AvoAppShortcuts.reveal(self.lastInstalledApps[engine.id] ?? [], device: engine.id, package: entry.id) { result in
                switch result {
                case .success(let path): NSWorkspace.shared.activateFileViewerSelecting([path])
                case .failure(let error): self.showError(error)
                }
            }
        }
    }
}

struct AppInstanceButton: View {
    @ObservedObject var model: CenterModel
    @ObservedObject var windows: AvoAppWindows
    let app: AndroidApp
    let engine: Device
    var destination: String? = nil

    var body: some View {
        let opening = windows.isOpening(device: engine.id, package: app.package)
        let running = windows.hasWindow(device: engine.id, package: app.package)
        let verb = opening ? model.text("正在启动", "Starting")
            : running ? model.text("返回窗口", "Return to Window") : model.text("打开", "Open")
        let title = destination.map { verb + " · " + $0 } ?? verb
        Button(title, systemImage: opening ? "hourglass" : running ? "macwindow" : "play") {
            model.openSeparateAppWindow(app, device: engine.id)
        }
        .disabled(opening || (!running && model.busy.contains(engine.id)))
        .help(title + " · " + app.name)
    }
}

private struct AppLibraryDetail: View {
    @ObservedObject var model: CenterModel
    let entry: LibraryApp
    let back: () -> Void
    private var instances: [Device] {
        model.devices.filter { model.lastInstalledApps[$0.id]?.contains(where: { $0.package == entry.id }) == true }
    }
    private var device: Device? { instances.first { $0.id == model.appPreferredDevices[entry.id] } ?? instances.first }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Button(model.text("返回应用库", "Back to App Library"), systemImage: "chevron.left", action: back)
                    .keyboardShortcut(.cancelAction)
                HStack(spacing: 16) {
                    WbAppIcon(symbol: WbIcon.appEmpty, imagePath: entry.app.icon, size: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.app.name).font(.windowHeading).lineLimit(1).help(entry.app.name)
                        Text(entry.app.package).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(entry.app.package).textSelection(.enabled)
                    }
                }
                HStack {
                    Text(model.text("分身", "Instances")).font(.headline)
                    Spacer()
                    if let device {
                        Button(model.text("新建分身", "New Instance")) { model.createAppInstance(entry.app, source: device) }
                            .buttonStyle(WbPillButtonStyle()).disabled(model.creatingAppInstance)
                    }
                }
                if instances.isEmpty {
                    Text(model.text("此应用已没有已安装的分身。", "This app has no installed instances.")).foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(instances) { engine in
                        instanceRow(engine, isDefault: device?.id == engine.id)
                        if engine.id != instances.last?.id { Divider() }
                    }
                }
                if device != nil {
                    VStack(spacing: 0) {
                        WbFormRow(label: model.text("窗口标题栏", "Window Title Bar")) {
                            Picker(model.text("窗口标题栏", "Window Title Bar"), selection: Binding(
                                get: { model.appTitlebarStyles[entry.id] ?? "" },
                                set: { model.setAppTitlebarStyle(entry.id, style: $0.isEmpty ? nil : $0) }
                            )) {
                                Text(model.text("跟随全局默认", "Use Global Default")).tag("")
                                Text(model.text("悬浮标题栏", "Floating Title Bar")).tag("floating")
                                Text(model.text("系统标题栏", "System Title Bar")).tag("system")
                            }.labelsHidden().wbDropdownStyle().frame(width: 200)
                        }
                    }
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func instanceRow(_ engine: Device, isDefault: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.engineDisplayName(engine)).font(.body.weight(.medium)).lineLimit(2)
                Text(engine.statusText(language: model.language)).font(.caption).foregroundStyle(.secondary)
            }
            if isDefault {
                Text(model.text("默认", "Default")).font(.caption.weight(.medium))
                    .foregroundStyle(WbColor.accentText)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(WbColor.accentContainer, in: Capsule())
            }
            Spacer(minLength: 6)
            AppInstanceButton(model: model, windows: model.avoAppWindows, app: entry.app, engine: engine)
                .labelStyle(.titleOnly).buttonStyle(WbPillButtonStyle())
            if !isDefault {
                Button(model.text("设为默认", "Set Default")) { model.setPreferredAppDevice(entry.id, device: engine.id) }
                    .buttonStyle(WbPillButtonStyle())
                    .disabled(!engine.running)
                    .help(model.text("启动引擎后可验证应用并设为默认", "Start the engine to verify the app and set it as default"))
            }
            Menu {
                model.instanceActions(entry, engine: engine)
                Divider()
                Button(model.text("卸载…", "Uninstall…"), role: .destructive) { model.uninstallLibraryApp(entry.app, device: engine) }
                    .disabled(model.busy.contains(engine.id))
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(model.text("\(engine.name)分身操作", "Actions for \(engine.name) instance"))
        }.padding(.vertical, 10)
    }
}

extension CenterModel {
    func engineDisplayName(_ engine: Device) -> String {
        for prefix in ["我的安卓手机 ", "My Android phone "] where engine.name.hasPrefix(prefix) {
            let number = engine.name.dropFirst(prefix.count)
            guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { break }
            if engine.id == sharedAppEngineID { return text("默认引擎", "Default Engine") }
            return text("引擎 \(number)", "Engine \(number)")
        }
        return engine.name
    }

    func appInstanceLabel(_ engine: Device) -> String { engineDisplayName(engine) }

    func createAppInstance(_ app: AndroidApp, source: Device) {
        guard !creatingAppInstance else { showError(text("正在创建分身。", "An instance is being created.")); return }
        guard let image = source.image.path else {
            showError(text("无法读取引擎镜像，不能创建分身。", "Cannot create an instance without the engine image."))
            return
        }
        creatingAppInstance = true
        notice = text("正在准备应用分身…", "Preparing app instance…")
        var createdEngine: Device?
        func finish(_ error: Error? = nil) {
            self.creatingAppInstance = false
            self.notice = ""
            if let error {
                let detail = self.readable(error)
                guard let createdEngine else { self.showError(detail); return }
                let alert = NSAlert()
                let name = self.engineDisplayName(createdEngine)
                alert.messageText = self.text("分身创建未完成", "Instance creation incomplete")
                alert.informativeText = self.text("\(detail)\n引擎“\(name)”已保留。", "\(detail)\nThe engine ‘\(name)’ was kept.")
                alert.addButton(withTitle: self.text("查看 \(name)", "View \(name)"))
                alert.addButton(withTitle: self.text("关闭", "Close"))
                if alert.runOwnedModal() == .alertFirstButtonReturn {
                    self.showAllDevices()
                    self.select(createdEngine.id)
                }
            }
        }
        call("device.details", ["device": source.id]) { result in
            do {
                let details = try self.decode(result.get(), as: Details.self)
                let config = details.config
                var number = 2
                func instanceName() -> String { self.text("\(app.name) 分身 \(number)", "\(app.name) Instance \(number)") }
                while self.devices.contains(where: { $0.name == instanceName() }) { number += 1 }
                let alert = NSAlert()
                alert.messageText = self.text("为 \(app.name) 创建分身？", "Create an instance of \(app.name)?")
                let sourceName = self.engineDisplayName(source)
                let ram = Int(config["hw.ramSize"] ?? "") ?? 3072
                let cpus = Int(config["hw.cpu.ncore"] ?? "") ?? 4
                let disk = details.data_mib ?? 8192
                alert.informativeText = self.text(
                    "将创建一台独立引擎（\(cpus) 核，\(ram) MiB 内存，\(disk) MiB 数据盘），启动新引擎和来源引擎“\(sourceName)”，并复制安装应用。新分身使用独立数据，可能需要重新登录或下载资源。",
                    "A separate engine (\(cpus) cores, \(ram) MiB RAM, \(disk) MiB data disk) will be created. The new engine and its source, \(sourceName), will start to copy the app. The instance has separate data and may require signing in or downloading resources again.")
                let nameField = NSTextField(string: instanceName())
                nameField.frame.size = NSSize(width: 290, height: 24)
                nameField.setAccessibilityLabel(self.text("新引擎名称", "New engine name"))
                alert.accessoryView = nameField
                alert.addButton(withTitle: self.text("创建分身", "Create Instance"))
                alert.addButton(withTitle: self.text("取消", "Cancel"))
                guard alert.runOwnedModal() == .alertFirstButtonReturn else { finish(); return }
                let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    finish(CenterMessageError(message: self.text("请输入新引擎名称。", "Enter a name for the new engine.")))
                    return
                }
                self.notice = self.text("正在创建引擎 \(name)…", "Creating engine \(name)…")
                let params: [String: Any] = [
                    "name": name, "image": image, "profile": source.profile,
                    "ram_mb": Int(config["hw.ramSize"] ?? "") ?? 3072,
                    "cpus": Int(config["hw.cpu.ncore"] ?? "") ?? 4,
                    "data_mb": details.data_mib ?? 8192,
                    "width": Int(config["hw.lcd.width"] ?? "") ?? 720,
                    "height": Int(config["hw.lcd.height"] ?? "") ?? 1280,
                    "density": Int(config["hw.lcd.density"] ?? "") ?? 320,
                    "root_mode": source.root.mode, "audio": details.audio_enabled ?? true,
                ]
                self.call("device.create", params) { result in
                    do {
                        let instance = try self.decode(result.get(), as: Device.self)
                        createdEngine = instance
                        self.notice = self.text("正在启动分身所需的引擎…", "Starting the engines for the new instance…")
                        if !self.devices.contains(where: { $0.id == instance.id }) { self.devices.append(instance) }
                        self.call("audio.output.get", ["device": source.id]) { muteResult in
                            do {
                                guard let muted = (try muteResult.get() as? [String: Any])?["muted"] as? Bool else {
                                    throw CenterMessageError(message: self.text("无法读取引擎静音状态。", "Could not read the engine mute setting."))
                                }
                                self.call("audio.output.set", ["device": instance.id, "muted": muted]) { setResult in
                                    guard case .success = setResult else { if case .failure(let error) = setResult { finish(error) }; return }
                                    self.start(source.id, batchCompletion: { sourceResult in
                                        guard case .success = sourceResult else { if case .failure(let error) = sourceResult { finish(error) }; return }
                                        self.start(instance.id, batchCompletion: { targetResult in
                                            guard case .success = targetResult else { if case .failure(let error) = targetResult { finish(error) }; return }
                                            self.notice = self.text("正在安装应用分身…", "Installing app instance…")
                                            self.call("app.copy_install", ["device": source.id, "target": instance.id, "package": app.package]) { result in
                                                switch result {
                                                case .failure(let error): finish(error)
                                                case .success:
                                                    self.rememberApps([app], device: instance.id)
                                                    self.refresh()
                                                    finish()
                                                    self.openSeparateAppWindow(app, device: instance.id)
                                                }
                                            }
                                        })
                                    })
                                }
                            } catch { finish(error) }
                        }
                    } catch { finish(error) }
                }
            } catch { finish(error) }
        }
    }

    /// Existing installations keep their current instance as the shared engine.
    /// Once chosen, do not silently switch to another instance if it disappears.
    private func sharedAppEngine() -> Device? {
        if let id = sharedAppEngineID { return devices.first { $0.id == id } }
        return devices.first(where: { $0.id == selected }) ?? devices.first
    }

    func setSharedAppEngine(_ id: String) {
        sharedAppEngineID = id.isEmpty ? nil : id
        UserDefaults.standard.set(sharedAppEngineID, forKey: "appLibrarySharedEngine")
    }

    func reloadLibraryApps(device: String, completion: @escaping (Result<Void, Error>) -> Void) {
        call("app.list", ["device": device]) { result in
            completion(Result {
                let list = try self.decode(result.get(), as: AppList.self)
                self.rememberApps(list.apps, device: device)
            })
        }
    }

    func chooseAppPackages(device: String? = nil, relativeTo owner: NSWindow? = nil) {
        guard !devices.isEmpty else {
            if isEmptyDeviceLibrary { openFirstEngineSetup() }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = PlayerDrop.packageTypes
        panel.message = text("选择 APK、XAPK、APKM 或 APKS。安装时将按需启动目标引擎。", "Choose APK, XAPK, APKM or APKS files. The target engine will start if needed.")
        guard panel.runOwnedModal(for: owner ?? NSApp.keyWindow) == .OK else { return }
        installAppPackages(panel.urls, preferredDevice: device, presentingWindow: owner)
    }

    var compatibilityFile: URL? {
        dataDirectory.map { URL(fileURLWithPath: $0).appendingPathComponent("compatibility.json") }
    }

    func showCompatibilityRecords() {
        settingsCategory = 6
        present(.settings)
        compatibilityVisible = compatibilityFile != nil
    }

    func diagnoseApp(_ app: AndroidApp, device: Device) {
        let engine = engineDisplayName(device)
        call("app.diagnose", ["device": device.id, "package": app.package]) { [weak self] result in
            guard let self else { return }
            do {
                let info = try result.get() as? [String: Any] ?? [:]
                func value(_ key: String) -> String {
                    if let text = info[key] as? String, !text.isEmpty { return text }
                    if let number = info[key] as? Int { return String(number) }
                    return "—"
                }
                let services = info["play_services_installed"] as? Bool == true
                    ? self.text("已安装", "Installed") : self.text("未检测到", "Not detected")
                var lines = [
                    "\(engine) · Android API \(value("api")) · \(value("device_abis"))",
                    "\(app.package) · \(value("version"))",
                    self.text("最低 / 目标 API", "Minimum / target API") + "  \(value("min_sdk")) / \(value("target_sdk"))",
                    self.text("应用架构", "App ABI") + "  " + value("app_abi"),
                    "Google Play services  " + services
                ]
                if info["abi_match"] as? Bool == false {
                    lines.append(self.text("应用架构与引擎不匹配，请尝试支持该架构的安装包。", "The app ABI differs from the engine. Try a build for this engine."))
                }
                if let min = info["min_sdk"] as? Int, let api = info["api"] as? Int, min > api {
                    lines.append(self.text("应用要求的最低 API 高于当前系统。", "The app requires a newer Android API."))
                }
                if info["launcher"] as? Bool == false {
                    lines.append(self.text("未检测到桌面启动入口。", "No launcher activity detected."))
                }
                if let code = info["last_exit_reason"] as? Int {
                    let reason: String
                    switch code {
                    case 3: reason = self.text("系统内存不足", "Low memory")
                    case 4: reason = self.text("应用崩溃", "App crash")
                    case 5: reason = self.text("原生代码崩溃", "Native crash")
                    case 6: reason = self.text("应用无响应", "App not responding")
                    case 10: reason = self.text("用户请求停止", "User requested")
                    default: reason = self.text("系统代码 ", "System code ") + String(code)
                    }
                    lines.append(self.text("最近一次进程退出", "Last process exit") + " · " + reason)
                }
                let alert = NSAlert()
                alert.messageText = app.name + self.text(" · 兼容性诊断", " · Compatibility Check")
                alert.informativeText = lines.joined(separator: "\n")
                alert.addButton(withTitle: self.text("完成", "Done"))
                alert.addButton(withTitle: self.text("复制结果", "Copy Results"))
                let rating = NSPopUpButton(frame: .zero, pullsDown: false)
                rating.addItems(withTitles: CompatibilityRecord.ratings(self))
                let note = NSTextField()
                note.placeholderString = self.text("测试备注（可选）", "Test notes (optional)")
                if self.compatibilityFile != nil {
                    let stack = NSStackView(views: [rating, note])
                    stack.orientation = .vertical
                    stack.alignment = .leading
                    note.widthAnchor.constraint(equalToConstant: 300).isActive = true
                    stack.frame.size = stack.fittingSize
                    alert.accessoryView = stack
                    alert.addButton(withTitle: self.text("保存记录", "Save Record"))
                }
                let response = alert.runOwnedModal()
                if response == .alertThirdButtonReturn, self.compatibilityFile != nil {
                    let item = CompatibilityRecord(id: UUID(), name: app.name, package: app.package,
                        engine: engine, version: value("version"), api: value("api"), date: Date(),
                        rating: rating.indexOfSelectedItem, note: note.stringValue, details: alert.informativeText)
                    guard let params = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any] else { return }
                    self.call("compatibility.save", params) { result in
                        if case .failure(let error) = result { self.showError(error); return }
                        self.showToast(self.text("已保存到本地兼容性记录。", "Compatibility record saved."), action: (
                            self.text("查看记录", "View Records"), { [weak self] in self?.showCompatibilityRecords() }
                        ))
                    }
                } else if response == .alertSecondButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(alert.informativeText, forType: .string)
                }
            } catch { self.showError(error) }
        }
    }

    func uninstallLibraryApp(_ app: AndroidApp, device: Device) {
        let alert = NSAlert()
        alert.messageText = text("卸载 \(app.name)？", "Uninstall \(app.name)?")
        let target = engineDisplayName(device)
        alert.alertStyle = .warning
        alert.informativeText = text("将删除“\(target)”中的 \(app.name) 及其数据。", "This removes \(app.name) and its data from \(target).")
        alert.addButton(withTitle: text("取消", "Cancel"))
        alert.addButton(withTitle: text("卸载", "Uninstall")).keyEquivalent = ""
        guard alert.runOwnedModal() == .alertSecondButtonReturn else { return }
        start(device.id, batchCompletion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): self.showError(error)
            case .success:
                self.operation("app.uninstall", id: device.id, params: ["package": app.package], then: { [weak self] in
                    guard let self, let installed = self.lastInstalledApps[device.id] else { return }
                    self.rememberApps(installed.filter { $0.package != app.package }, device: device.id)
                })
            }
        })
    }

    func receiveAppPackages(_ providers: [NSItemProvider], preferredDevice: String? = nil) -> Bool {
        guard !providers.isEmpty, !devices.isEmpty else { return false }
        var packages: [URL] = []
        var skipped: [String] = []
        func read(_ index: Int) {
            guard index < providers.count else {
                installAppPackages(packages, preferredDevice: preferredDevice, skipped: skipped)
                return
            }
            providers[index].loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                DispatchQueue.main.async {
                    if let url, url.isFileURL, PlayerDrop.isPackage(url) {
                        packages.append(url)
                    } else {
                        skipped.append(url?.lastPathComponent ?? providers[index].suggestedName
                                       ?? self.text("文件 \(index + 1)", "File \(index + 1)"))
                    }
                    read(index + 1)
                }
            }
        }
        read(0)
        return true
    }

    func installAppPackages(_ packages: [URL], preferredDevice: String? = nil,
                            skipped: [String] = [], presentingWindow: NSWindow? = nil, completion: (() -> Void)? = nil) {
        guard !packages.isEmpty else {
            if !skipped.isEmpty {
                showError(text("没有可安装的文件：", "No supported packages: ") + skipped.joined(separator: ", "))
            }
            completion?()
            return
        }
        guard !installingAppPackages else { showError(text("已有应用正在安装。", "An app installation is already in progress.")); completion?(); return }
        let candidates = devices
        guard let first = candidates.first else {
            showError(text("请先创建引擎，再安装应用。", "Create an engine before installing apps."))
            completion?()
            return
        }
        let explicitTarget = preferredDevice.flatMap { id in candidates.first { $0.id == id } }
        let suggested = explicitTarget ?? sharedAppEngine() ?? first
        let unavailableDefault = sharedAppEngineID != nil && sharedAppEngine() == nil
        let chooseTarget = explicitTarget == nil && (candidates.count > 1 || preferredDevice != nil || unavailableDefault)
        let owner = presentingWindow ?? NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow ?? centerWindow
        func presentInstallAlert(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
            if let window = owner ?? centerWindow { alert.beginSheetModal(for: window, completionHandler: completion) }
            else { completion(alert.runOwnedModal()) }
        }
        if chooseTarget || !skipped.isEmpty {
            let alert = NSAlert()
            alert.messageText = text("确认安装应用", "Confirm App Installation")
            let ignored = skipped.joined(separator: "\n")
            let summary = [text("将安装 \(packages.count) 个应用", "\(packages.count) apps to install"),
                           skipped.isEmpty ? nil : text("将跳过不支持的文件：", "Unsupported files will be skipped:") + "\n" + ignored]
                .compactMap { $0 }.joined(separator: "\n\n")
            alert.informativeText = (preferredDevice != nil || unavailableDefault) && explicitTarget == nil
                ? text("原目标引擎不可用。", "The previous target engine is unavailable.")
                : text("目标引擎将在需要时启动。", "The target engine will start if needed.")
            let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 380, height: 160))
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.addArrangedSubview(NSTextField(labelWithString: text("安装到", "Install to")))
            let picker = NSPopUpButton()
            let titles = candidates.map(engineDisplayName)
            let duplicateTitles = Set(titles).count < titles.count
            for (index, title) in titles.enumerated() {
                picker.addItem(withTitle: duplicateTitles ? "\(index + 1). \(title)" : title)
                picker.lastItem?.representedObject = candidates[index].id
            }
            picker.selectItem(at: candidates.firstIndex(where: { $0.id == suggested.id }) ?? 0)
            picker.isEnabled = explicitTarget == nil && candidates.count > 1
            stack.addArrangedSubview(picker)
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            let list = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 105))
            list.font = .systemFont(ofSize: 13)
            list.string = summary
            list.isEditable = false
            list.isVerticallyResizable = true
            list.autoresizingMask = [.width]
            scroll.documentView = list
            stack.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalToConstant: 380).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 105).isActive = true
            alert.accessoryView = stack
            alert.addButton(withTitle: text("安装", "Install"))
            alert.addButton(withTitle: text("取消", "Cancel"))
            presentInstallAlert(alert) { response in
                guard response == .alertFirstButtonReturn, let id = picker.selectedItem?.representedObject as? String,
                      let engine = self.devices.first(where: { $0.id == id }) else { completion?(); return }
                begin(engine)
            }
        } else { begin(suggested) }
        func begin(_ engine: Device) {
            guard !installingAppPackages else { showError(text("已有应用正在安装。", "An installation is in progress.")); completion?(); return }
            let id = engine.id
            let target = engineDisplayName(engine)
            var results: [(source: URL, package: String?, name: String?, error: String?)] = []

            func showProgress(_ title: String, index: Int? = nil, detail: String? = nil, fraction: Double? = nil) {
                let position = index.map { "\($0 + 1)/\(packages.count)" }
                let subtitle = [target, position, detail].compactMap { $0 }.joined(separator: " · ")
                appInstallation = AppInstallationProgress(device: id, title: title, detail: subtitle,
                                                           fraction: fraction.map { min(max($0, 0), 1) })
            }

            func displayName(_ result: (source: URL, package: String?, name: String?, error: String?)) -> String {
                if let package = result.package,
                   let app = lastInstalledApps[id]?.first(where: { $0.package == package && $0.name != package }) {
                    return app.name
                }
                if let name = result.name, name != result.package, !name.isEmpty { return name }
                return result.source.lastPathComponent
            }

            func refreshAfterInstall() {
                showProgress(text("正在刷新应用列表…", "Refreshing app list…"))
                reloadLibraryApps(device: id) { result in finish(refreshResult: result) }
            }

            func finish(refreshResult: Result<Void, Error>? = nil) {
                appInstallation = nil
                let failed = results.filter { $0.error != nil }.map(\.source)
                let alert = NSAlert()
                alert.messageText = text("\(target) 的安装结果", "Installation Results for \(target)")
                let openApp: AndroidApp?
                if packages.count == 1, failed.isEmpty, let package = results.first?.package {
                    openApp = AndroidApp(package: package, name: displayName(results[0]),
                                         icon: lastInstalledApps[id]?.first { $0.package == package }?.icon)
                } else { openApp = nil }
                let names = results.map(displayName)
                let nameCounts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
                let summary = zip(results, names).map { result, name in
                    let filename = result.source.lastPathComponent
                    let label = nameCounts[name, default: 0] > 1 && filename != name ? "\(name) (\(filename))" : name
                    return label + " · " + (result.error ?? text("已安装", "Installed"))
                }.joined(separator: "\n")
                let refreshMessage: String?
                let refreshFailed: Bool
                switch refreshResult {
                case .success?:
                    refreshMessage = text("应用列表已更新。", "App list updated.")
                    refreshFailed = false
                case .failure(let error)?:
                    refreshMessage = text("应用列表更新失败：", "Could not update the app list: ") + readable(error)
                    refreshFailed = true
                    alert.alertStyle = .warning
                case nil:
                    refreshMessage = nil
                    refreshFailed = false
                }
                if failed.isEmpty && !refreshFailed {
                    if let openApp, let installed = lastInstalledApps[id]?.first(where: { $0.package == openApp.package }) {
                        let message = text("已将「\(openApp.name)」安装到「\(target)」。", "Installed \(openApp.name) on \(target).")
                        showToast(message, action: (text("打开", "Open"), { [weak self] in
                            self?.openSeparateAppWindow(installed, device: id)
                        }))
                    } else {
                        let count = results.count
                        showToast(text("已在「\(target)」安装 \(count) 个应用。",
                                       count == 1 ? "Installed one app on \(target)." : "Installed \(count) apps on \(target)."))
                    }
                    completion?()
                    return
                }
                if results.count <= 3 {
                    alert.informativeText = [summary, refreshMessage].compactMap { $0 }.joined(separator: "\n\n")
                } else {
                    alert.informativeText = refreshMessage ?? ""
                    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 180))
                    let list = NSTextView(frame: scroll.bounds)
                    list.font = .systemFont(ofSize: 13)
                    list.string = summary
                    list.isEditable = false
                    list.isVerticallyResizable = true
                    list.autoresizingMask = [.width]
                    scroll.documentView = list
                    scroll.hasVerticalScroller = true
                    alert.accessoryView = scroll
                }
                alert.addButton(withTitle: text("关闭", "Close"))
                var followUps: [() -> Void] = []
                if refreshFailed {
                    alert.addButton(withTitle: text("重新读取此引擎", "Reload This Engine"))
                    followUps.append(refreshAfterInstall)
                }
                if !failed.isEmpty {
                    alert.addButton(withTitle: text("重试失败项", "Retry Failed Items"))
                    followUps.append { self.installAppPackages(failed, preferredDevice: id, presentingWindow: owner, completion: completion) }
                }
                if let openApp {
                    alert.addButton(withTitle: text("打开 \(openApp.name)", "Open \(openApp.name)"))
                    followUps.append { self.openSeparateAppWindow(openApp, device: id); completion?() }
                }
                presentInstallAlert(alert) { response in
                    let index = response.rawValue - NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
                    if followUps.indices.contains(index) { followUps[index]() } else { completion?() }
                }
            }
            func install(_ index: Int) {
                guard index < packages.count else {
                    guard results.contains(where: { $0.error == nil }) else { finish(); return }
                    refreshAfterInstall()
                    return
                }
                let source = packages[index]
                let staged = FileManager.default.temporaryDirectory.appendingPathComponent("miko-install-\(UUID().uuidString).\(source.pathExtension)")
                var identifiedPackage: String?
                var appName: String?
                func complete(error: String? = nil) {
                    try? FileManager.default.removeItem(at: staged)
                    results.append((source, identifiedPackage, appName, error))
                    install(index + 1)
                }
                showProgress(text("正在读取安装包…", "Reading app package…"), index: index)
                DispatchQueue.global(qos: .userInitiated).async {
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    let copied = Result { try FileManager.default.copyItem(at: source, to: staged) }
                    DispatchQueue.main.async {
                        switch copied {
                        case .failure(let error): complete(error: self.readable(error))
                        case .success:
                            self.call("app.inspect", ["apk": staged.path, "language": self.language == 0 ? "en" : "zh"]) { inspection in
                                let info = (try? inspection.get()) as? [String: Any]
                                let package = info?["package"] as? String
                                identifiedPackage = package
                                appName = info?["name"] as? String
                                let title = appName.map { self.text("正在安装 \($0)…", "Installing \($0)…") }
                                    ?? self.text("正在安装应用…", "Installing app…")
                                showProgress(title, index: index)
                                let params: [String: Any] = ["apk": staged.path, "replace": true]
                                let installProgress: BatchDeviceOperations.Progress = { message, _, fraction in
                                    let step = OperationMessages.progress(message, language: self.language)
                                    showProgress(title, index: index, detail: step.isEmpty ? nil : step, fraction: fraction)
                                }
                                func useInstalledPackage(_ value: Any) {
                                    identifiedPackage = (value as? [String: Any])?["package"] as? String ?? identifiedPackage
                                }
                                self.operation("file.install", id: id, params: params, batchProgress: installProgress, batchCompletion: { result in
                                    switch result {
                                    case .success: complete()
                                    case .failure(let error):
                                        guard let package, CenterModel.isSignatureMismatch(error.localizedDescription) else {
                                            complete(error: self.readable(error))
                                            return
                                        }
                                        let conflictName = self.lastInstalledApps[id]?.first { $0.package == package && $0.name != package }?.name
                                            ?? appName ?? self.text("此应用", "This App")
                                        let alert = NSAlert()
                                        alert.alertStyle = .warning
                                        alert.messageText = self.text("\(conflictName) 的签名不一致", "\(conflictName) Signatures Do Not Match")
                                        alert.informativeText = self.text("继续会先卸载“\(target)”中的 \(conflictName)，并永久删除该应用的数据。",
                                                                          "Continuing uninstalls \(conflictName) from \(target) and permanently removes its data.")
                                        alert.addButton(withTitle: self.text("取消", "Cancel"))
                                        alert.addButton(withTitle: self.text("卸载并重新安装", "Uninstall and Reinstall")).keyEquivalent = ""
                                        presentInstallAlert(alert) { response in
                                        guard response == .alertSecondButtonReturn else {
                                            complete(error: self.text("已取消签名冲突处理", "Signature conflict replacement cancelled"))
                                            return
                                        }
                                        self.operation("app.uninstall", id: id, params: ["package": package], batchCompletion: { removed in
                                            switch removed {
                                            case .failure(let error): complete(error: self.readable(error))
                                            case .success:
                                                self.operation("file.install", id: id, params: params, batchProgress: installProgress, batchCompletion: { retry in
                                                    switch retry {
                                                    case .success: complete()
                                                    case .failure(let error): complete(error: self.readable(error))
                                                    }
                                                }, valueCompletion: useInstalledPackage)
                                            }
                                        })
                                        }
                                    }
                                }, valueCompletion: useInstalledPackage)
                            }
                        }
                    }
                }
            }
            let bootTitle = engine.running
                ? text("正在连接引擎以安装应用…", "Connecting to the engine to install apps…")
                : text("正在启动引擎以安装应用…", "Starting the engine to install apps…")
            showProgress(bootTitle)
            start(id, batchProgress: { message, _, fraction in
                let step = OperationMessages.progress(message, language: self.language)
                showProgress(bootTitle, detail: step.isEmpty ? nil : step, fraction: fraction)
            }, batchCompletion: { result in
                switch result {
                case .failure(let error):
                    results = packages.map { ($0, nil, nil, self.readable(error)) }
                    finish()
                case .success:
                    install(0)
                }
            })
        }
    }
}
