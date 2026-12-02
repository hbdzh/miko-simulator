// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI

struct FolderSyncView: View {
    @ObservedObject var model: CenterModel
    let device: Device
    private struct Share: Decodable {
        let shared_dir: String?
        let shared_guest_path: String?
        let shared_mount: String?
    }
    @State private var share: Share?
    @State private var shareLoading = false
    @State private var shareError: String?
    @State private var listError: String?
    @State private var listLoading = false
    @State private var listRequest = 0
    @State private var listUpdatedAt: Date?
    @State private var removalErrors: [String: String] = [:]
    @State private var conflictFailures: [ConflictKey: ConflictFailure] = [:]
    @State private var localFolder: URL?
    @State private var configuringSync = false

    private struct ConflictKey: Hashable {
        let syncID: String
        let path: String
    }

    private struct ConflictFailure {
        let resolution: String
        let message: String
    }
    @State private var folderSyncs: [[String: Any]] = []
    @State private var syncDirection = "bidirectional"
    @State private var autoResume = true
    @State private var customRemote = false
    @State private var remotePath = ""
    @State private var working = false
    @State private var error = ""

    private let syncTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private func t(_ chinese: String, _ english: String) -> String { model.text(chinese, english) }
    private var currentDevice: Device { model.devices.first(where: { $0.id == device.id }) ?? device }
    private var running: Bool { currentDevice.running }
    var body: some View {
        ScrollView {
          VStack(alignment: .leading, spacing: WbSpace.xl) {
            DeviceToolPageGroup(t("共享文件夹", "Shared folder")) {
                LabeledContent("Mac") {
                    HStack {
                        Text(share?.shared_dir ?? t("首次启动引擎后创建", "Created on first engine start")).textSelection(.enabled)
                        if let path = share?.shared_dir {
                            Button(t("在 Finder 中打开", "Open in Finder")) { NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)) }
                                .buttonStyle(WbPillButtonStyle())
                        }
                    }
                }
                LabeledContent("Android", value: share?.shared_guest_path ?? "—")
                LabeledContent(t("状态", "Status"), value: shareStatus)
                if let shareError {
                    Label(shareError, systemImage: WbIcon.warning)
                        .font(.caption).foregroundStyle(WbColor.negative).textSelection(.enabled)
                    Button(t("重新读取共享目录", "Retry reading shared folder"), action: loadShare)
                        .disabled(shareLoading)
                } else if share?.shared_mount == "failed", running {
                    Button(t("重新读取挂载状态", "Refresh mount status"), action: loadShare).disabled(shareLoading)
                }
            }
            DeviceToolPageGroup {
                if listUpdatedAt == nil {
                    if listError == nil || listLoading {
                        ProgressView(t("正在读取同步任务…", "Loading folder syncs…")).controlSize(.small)
                    }
                } else if folderSyncs.isEmpty {
                    HStack(spacing: WbSpace.md) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(WbColor.textTertiary)
                            .frame(width: 24, height: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(listError == nil
                                 ? t("暂无活动同步", "No active folder syncs")
                                 : t("上次读取时没有同步任务", "No syncs at the last successful read"))
                                .wbFont(WbType.body)
                                .foregroundStyle(WbColor.textSecondary)
                            if listError == nil {
                                Text(running
                                     ? t("点击「新建文件夹同步…」即可添加。", "Click “New Folder Sync…” to add one.")
                                     : t("请先启动引擎，再添加文件夹同步。", "Start the engine to add a folder sync."))
                                    .wbFont(WbType.caption)
                                    .foregroundStyle(WbColor.textSecondary)
                            }
                        }
                    }
                    .padding(.vertical, WbSpace.xs)
                } else {
                    let rows = folderSyncs.compactMap { item in
                        (item["id"] as? String).map { (id: $0, item: item) }
                    }
                    ForEach(rows, id: \.id) { row in syncRow(row.item) }
                }
                if let listError {
                    Label(listError, systemImage: WbIcon.warning)
                        .wbFont(WbType.caption).foregroundStyle(WbColor.negative).textSelection(.enabled)
                    if let listUpdatedAt {
                        let timestamp = listUpdatedAt.formatted(date: .abbreviated, time: .shortened)
                        Text(t("上次读取于 \(timestamp)", "Last updated \(timestamp)"))
                            .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
                    }
                    Button(t("重新读取同步任务", "Retry loading syncs")) { load() }.disabled(listLoading || working)
                }
            } header: {
                HStack {
                    Text(t("文件夹同步", "Folder syncs"))
                    Spacer()
                    if listUpdatedAt != nil {
                        Text(t("\(folderSyncs.count) 个", "\(folderSyncs.count)"))
                            .foregroundStyle(WbColor.textSecondary).monospacedDigit()
                    }
                    startSyncButton
                }
            }

          }
          .labeledContentStyle(DeviceToolFieldStyle())
          .padding(WbSpace.xl)
          .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(WbColor.surface)
        .tint(WbColor.accent)
        .sheet(isPresented: $configuringSync) { syncSetup }
        .onAppear { load(); loadShare() }
        .onReceive(syncTimer) { _ in
            if running && !working { load(silent: true); if share?.shared_mount == "waiting" { loadShare() } }
        }
        .onChange(of: running) { _ in load(silent: true); loadShare() }
    }

    private var shareStatus: String {
        if shareLoading && share == nil && shareError == nil { return t("正在读取共享目录…", "Reading shared folder…") }
        if shareError != nil { return t("读取失败", "Could not read shared folder") }
        if !running { return t("引擎已停止", "Engine stopped") }
        switch share?.shared_mount {
        case "mounted": return t("已挂载 · 双向读写", "Mounted · Read and write")
        case "failed": return t("挂载失败", "Mount failed")
        case "waiting": return t("正在等待 Android 存储解锁…", "Waiting for Android storage to unlock…")
        default: return t("尚未取得挂载状态", "Mount status unavailable")
        }
    }

    private var defaultRemotePath: String {
        "/sdcard/Download/" + (localFolder?.lastPathComponent ?? "…")
    }

    private var targetRemotePath: String {
        customRemote
            ? remotePath.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            : defaultRemotePath
    }

    private var validRemotePath: Bool {
        let path = targetRemotePath
        return path.hasPrefix("/") && !path.contains(where: { "\n\r\0".contains($0) })
            && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    private var syncSetup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("新建文件夹同步", "New Folder Sync")).font(.headline)
            DeviceToolPageGroup(t("同步两端", "Sync endpoints")) {
                LabeledContent("Mac") {
                    Text(localFolder?.path ?? "").textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent(model.engineDisplayName(currentDevice)) {
                    Text(targetRemotePath).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            DeviceToolPageGroup(t("新任务设置", "New sync settings")) {
                LabeledContent(t("同步方向", "Direction")) {
                    Picker("", selection: $syncDirection) {
                        Text(t("双向同步（Mac 与引擎互通）", "Bidirectional (Mac & engine)")).tag("bidirectional")
                        Text(t("单向同步（Mac 到引擎）", "One-way (Mac to engine)")).tag("one_way")
                    }.wbDropdownStyle()
                    .labelsHidden()
                    .frame(width: 220)
                    .accessibilityLabel(t("同步方向", "Direction"))
                }

                LabeledContent(t("引擎目录", "Engine folder")) {
                    if customRemote {
                        HStack(spacing: WbSpace.xs) {
                            TextField("", text: $remotePath, prompt: Text(defaultRemotePath))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 200)
                            Button(t("默认", "Default")) {
                                remotePath = ""
                                customRemote = false
                            }
                            .buttonStyle(WbPillButtonStyle())
                            .controlSize(.small)
                        }
                    } else {
                        HStack(spacing: WbSpace.sm) {
                            Text(defaultRemotePath)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(WbColor.textSecondary)
                            Button(t("自定义", "Custom")) {
                                remotePath = defaultRemotePath
                                customRemote = true
                            }
                            .buttonStyle(WbPillButtonStyle())
                            .controlSize(.small)
                        }
                    }
                }

                Text(syncDirection == "bidirectional"
                     ? t("双向同步修改与删除；双方内容都变化或删除与修改冲突时，保留文件并由你选择。",
                         "Syncs edits and deletions both ways. When both sides change or a deletion conflicts with an edit, files are kept for you to choose.")
                     : t("仅将 Mac 的更改与删除单向同步到引擎；引擎端同名文件会被替换，引擎独有文件会保留。",
                         "Mirrors Mac edits and deletions to the engine; matching engine files are replaced, while engine-only files are preserved."))
                    .wbFont(WbType.caption)
                    .foregroundStyle(WbColor.textSecondary)
                Toggle(t("引擎启动后自动恢复", "Resume automatically when the engine starts"), isOn: $autoResume)
                Text(t("同步中断、引擎重置或文件夹变化时会暂停恢复，请检查两端文件。", "Recovery pauses if sync was interrupted or the engine data or folder changed; review both folders."))
                    .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
            }

            if !validRemotePath {
                Text(t("请输入 Android 上的绝对目录路径。", "Enter an absolute folder path on Android."))
                    .font(.caption).foregroundStyle(WbColor.negative)
            }
            if !error.isEmpty {
                Label(error, systemImage: WbIcon.warning).font(.caption)
                    .foregroundStyle(WbColor.negative).textSelection(.enabled)
            }
            DeviceToolActions {
                if working { ProgressView().controlSize(.small) }
                Button(t("更换 Mac 文件夹…", "Change Mac folder…"), action: pickAndStartSync)
                Button(t("取消", "Cancel")) { configuringSync = false }.keyboardShortcut(.cancelAction)
                Button(t("开始同步", "Start sync"), action: startSync)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!running || !validRemotePath)
            }
        }
        .labeledContentStyle(DeviceToolFieldStyle())
        .padding(24).frame(width: 565).tint(WbColor.accent)
        .disabled(working).interactiveDismissDisabled(working)
    }

    @ViewBuilder
    private var startSyncButton: some View {
        let button = Button { pickAndStartSync() } label: {
            Label(t("新建文件夹同步…", "New Folder Sync…"), systemImage: WbIcon.plus)
        }
        .disabled(!running || working)
        .fixedSize()
        .help(t("选择 Mac 文件夹开始同步", "Choose a Mac folder to sync"))

        if running && !working {
            button.buttonStyle(.borderedProminent).controlSize(.regular).tint(WbColor.accent)
        } else {
            button.buttonStyle(WbPillButtonStyle()).controlSize(.regular)
        }
    }

    // MARK: - Row

    private func syncRow(_ item: [String: Any]) -> some View {
        let isBidi = (item["direction"] as? String) == "bidirectional"
        let arrow = isBidi ? "↔" : "→"
        let local = item["local"] as? String ?? "—"
        let folderName = local == "—" ? "—" : URL(fileURLWithPath: local).lastPathComponent
        let remote = item["remote"] as? String ?? "—"
        let syncID = item["id"] as? String ?? ""
        let state = item["state"] as? String ?? ""
        let pushed = item["pushed"] as? Int ?? 0
        let pulled = item["pulled"] as? Int ?? 0
        let files = item["files"] as? Int ?? 0
        let conflicts = item["conflicts"] as? [[String: Any]] ?? []

        return VStack(alignment: .leading, spacing: WbSpace.sm) {
            HStack(alignment: .center, spacing: WbSpace.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill((isBidi ? WbColor.accent : Color.secondary).opacity(0.12))
                        .frame(width: 28, height: 28)
                    Image(systemName: isBidi ? "arrow.left.arrow.right" : "arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isBidi ? WbColor.accent : WbColor.textSecondary)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: WbSpace.xs) {
                        Text(folderName)
                            .wbFont(WbType.body.weighted(.medium))
                            .foregroundStyle(WbColor.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(isBidi ? t("双向", "2-way") : t("单向", "1-way"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isBidi ? WbColor.accent : WbColor.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background((isBidi ? WbColor.accent : Color.secondary).opacity(0.12), in: Capsule())
                    }
                    Text("\(local) \(arrow) \(remote)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if !state.isEmpty {
                        let statsText = isBidi
                            ? t("\(syncStateText(state)) · ↑\(pushed) ↓\(pulled) · \(files) 个文件",
                                "\(syncStateText(state)) · ↑\(pushed) ↓\(pulled) · \(files) files")
                            : t("\(syncStateText(state)) · 已推送 \(pushed) / \(files)",
                                "\(syncStateText(state)) · Pushed \(pushed) / \(files)")
                        Text(statsText)
                            .wbFont(WbType.caption)
                            .foregroundStyle(WbColor.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: WbSpace.xs) {
                    if local != "—" {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: local)])
                        } label: {
                            Image(systemName: WbIcon.folder)
                        }
                        .buttonStyle(WbPillButtonStyle())
                        .controlSize(.small)
                        .help(t("在访达中显示", "Reveal in Finder"))
                        .accessibilityLabel(t("在访达中显示", "Reveal in Finder"))
                    }

                    if !syncID.isEmpty {
                        Button(removalErrors[syncID] == nil ? t("移除同步…", "Remove Sync…") : t("重试移除…", "Retry removal…")) { stopSync(syncID, autoResume: item["auto_resume"] as? Bool == true) }
                            .buttonStyle(WbPillButtonStyle())
                            .controlSize(.small)
                            .disabled(working)
                    }
                }
            }

            if let failure = removalErrors[syncID] {
                Label(failure, systemImage: WbIcon.warning).font(.caption)
                    .foregroundStyle(WbColor.negative).textSelection(.enabled).padding(.leading, 40)
            }
            if let lastError = item["last_error"] as? String, !lastError.isEmpty {
                Label(recoveryError(lastError), systemImage: WbIcon.warning)
                    .wbFont(WbType.caption)
                    .foregroundStyle(WbColor.negative)
                    .textSelection(.enabled)
                    .padding(.leading, 40)
            }

            if !syncID.isEmpty && !conflicts.isEmpty && state != "waiting" && state != "blocked" {
                VStack(alignment: .leading, spacing: WbSpace.xs) {
                    let versions = conflicts.compactMap { item in
                        (item["path"] as? String).map { (path: $0, item: item) }
                    }
                    ForEach(versions, id: \.path) { version in
                        conflictRow(version.item, path: version.path, syncID: syncID, local: local)
                    }
                }
                .padding(WbSpace.sm)
                .background(WbStatus.warning.container, in: RoundedRectangle(cornerRadius: WbRadius.sm))
                .padding(.leading, 40)
            }
        }
        .padding(.vertical, WbSpace.xxs)
    }

    private func conflictRow(_ conflict: [String: Any], path: String, syncID: String, local: String) -> some View {
        let key = ConflictKey(syncID: syncID, path: path)
        let failure = conflictFailures[key]
        let localExists = conflict["local_exists"] as? Bool == true
        let remoteExists = conflict["remote_exists"] as? Bool == true
        let bothExist = localExists && remoteExists
        func resolve(_ choice: String) {
            let deletionSide: String?
            if choice == "keep_local", !localExists, remoteExists {
                deletionSide = t("引擎", "Engine")
            } else if choice == "keep_remote", localExists, !remoteExists {
                deletionSide = "Mac"
            } else {
                deletionSide = nil
            }
            if let deletionSide {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = t("从 \(deletionSide) 也删除此文件？", "Also delete this file from \(deletionSide)?")
                alert.informativeText = t("「\(path)」目前只存在于 \(deletionSide)，继续会删除这份文件。",
                                          "“\(path)” exists only on \(deletionSide). Continuing deletes the remaining copy.")
                alert.addButton(withTitle: t("取消", "Cancel"))
                alert.addButton(withTitle: t("删除文件", "Delete File")).keyEquivalent = ""
                guard alert.runOwnedModal() == .alertSecondButtonReturn else { return }
            }
            resolveConflict(id: syncID, path: path, resolution: choice)
        }
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if let failure {
                    Label(failure.message, systemImage: WbIcon.warning)
                        .foregroundStyle(WbColor.negative).textSelection(.enabled)
                    Button(t("重试上次处理", "Retry last resolution")) {
                        resolve(failure.resolution)
                    }.disabled(working)
                }
                Text("Mac · " + conflictVersion(conflict, side: "local"))
                Text(t("引擎 · ", "Engine · ") + conflictVersion(conflict, side: "remote"))
                if local != "—", localExists {
                    let folder = URL(fileURLWithPath: local, isDirectory: true).standardizedFileURL
                    let version = folder.appendingPathComponent(path).standardizedFileURL
                    if version.path.hasPrefix(folder.path + "/") {
                        Button(t("在访达中显示 Mac 版本", "Reveal Mac Version in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([version])
                        }
                    }
                }
                if bothExist {
                    Text(t("保留一侧会替换另一侧；保留两者会将其中一份改名。", "Keeping one replaces the other. Keeping both renames one copy."))
                        .foregroundStyle(.secondary)
                    DeviceToolActions {
                        Button(t("保留两者", "Keep Both")) { resolve("keep_both") }.buttonStyle(.borderedProminent)
                        Button(t("保留 Mac", "Keep Mac")) { resolve("keep_local") }
                        Button(t("保留引擎", "Keep Engine")) { resolve("keep_remote") }
                    }.disabled(working)
                } else if localExists || remoteExists {
                    DeviceToolActions {
                        Button(localExists ? t("从 Mac 恢复到引擎", "Restore to Engine from Mac")
                                           : t("从引擎恢复到 Mac", "Restore to Mac from Engine")) {
                            resolve("keep_both")
                        }.buttonStyle(.borderedProminent)
                        Button(localExists ? t("从 Mac 也删除…", "Also Delete from Mac…")
                                           : t("从引擎也删除…", "Also Delete from Engine…"), role: .destructive) {
                            resolve(localExists ? "keep_remote" : "keep_local")
                        }
                    }.disabled(working)
                }
            }.padding(.vertical, 6)
        } label: {
            Label(failure == nil ? path : path + " · " + t("处理失败", "Resolution failed"), systemImage: WbIcon.warning).lineLimit(2)
        }.font(.caption)
    }

    private func conflictVersion(_ conflict: [String: Any], side: String) -> String {
        guard conflict[side + "_exists"] as? Bool == true else { return t("已删除或不存在", "Deleted or missing") }
        let size = (conflict[side + "_size"] as? Int64).map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let date = (conflict[side + "_modified"] as? Double).map {
            Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened)
        }
        let details = [date, size].compactMap { $0 }.joined(separator: " · ")
        return details.isEmpty ? t("可用", "Available") : details
    }

    // MARK: - Helpers & RPC

    private func syncStateText(_ state: String) -> String {
        switch state {
        case "mirroring": return t("首次同步", "Initial sync")
        case "syncing": return t("正在同步", "Syncing")
        case "watching": return t("已同步", "Up to date")
        case "waiting": return t("等待引擎启动", "Waiting for engine")
        case "blocked": return t("恢复已暂停，请检查文件", "Recovery paused; review files")
        default: return state
        }
    }

    private func recoveryError(_ message: String) -> String {
        if message.hasPrefix("sync was interrupted") {
            return t("同步曾在写入期间中断。请先检查 Mac 和引擎两端文件，再移除该任务并重新建立同步。", "Sync was interrupted while writing. Review both folders, then remove this task and start a new sync.")
        }
        if message.hasPrefix("sync folder or device data changed") || message.hasPrefix("device sync folder is missing or changed") {
            return t("引擎数据或同步文件夹已变化，自动恢复已暂停。请检查两端文件后移除任务并重新建立同步。", "Engine data or a synced folder changed, so recovery is paused. Review both folders, remove the task, and start a new sync.")
        }
        return OperationMessages.error(message, language: model.language)
    }

    private func loadShare() {
        guard !shareLoading else { return }
        shareLoading = true
        model.call("device.details", ["device": device.id]) { result in
            defer { shareLoading = false }
            do {
                share = try model.decode(result.get(), as: Share.self)
                shareError = nil
            } catch {
                shareError = model.readable(error)
            }
        }
    }

    private func load(silent: Bool = false) {
        if silent && listLoading { return }
        listRequest += 1
        let request = listRequest
        listLoading = true
        model.call("file.sync.list", ["device": device.id]) { result in
            guard request == listRequest else { return }
            listLoading = false
            do {
                guard let rows = try result.get() as? [[String: Any]] else {
                    throw CenterMessageError(message: t("同步任务列表格式无效。", "Invalid folder sync list."))
                }
                folderSyncs = rows
                listUpdatedAt = Date()
                listError = nil
            } catch {
                listError = model.readable(error)
            }
        }
    }

    private func pickAndStartSync() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        if !configuringSync {
            syncDirection = "bidirectional"
            autoResume = true
            customRemote = false
            remotePath = ""
        }
        localFolder = url.resolvingSymlinksInPath()
        error = ""
        configuringSync = true
    }

    private func startSync() {
        guard let url = localFolder, validRemotePath, running, !working else { return }
        working = true
        error = ""
        model.call("file.sync.start", [
            "device": device.id, "local": url.path, "remote": targetRemotePath,
            "direction": syncDirection, "auto_resume": autoResume
        ]) { result in
            working = false
            switch result {
            case .success:
                configuringSync = false
                load()
            case .failure(let failure):
                error = model.readable(failure)
            }
        }
    }

    private func stopSync(_ syncID: String, autoResume: Bool) {
        if autoResume {
            let alert = NSAlert()
            alert.messageText = t("移除此文件夹同步？", "Remove this folder sync?")
            alert.informativeText = t("同步及自动恢复会停止，两端文件不会因此被删除。重新建立同步前请检查两端文件。", "Sync and automatic recovery will stop. Files on both sides will be kept. Review both folders before starting a new sync.")
            alert.addButton(withTitle: t("移除同步", "Remove Sync"))
            alert.addButton(withTitle: t("取消", "Cancel"))
            guard alert.runOwnedModal() == .alertFirstButtonReturn else { return }
        }
        working = true
        model.call("file.sync.stop", ["id": syncID]) { result in
            working = false
            switch result {
            case .failure(let failure): removalErrors[syncID] = model.readable(failure)
            case .success:
                removalErrors.removeValue(forKey: syncID)
                conflictFailures = conflictFailures.filter { $0.key.syncID != syncID }
            }
            load()
        }
    }

    private func resolveConflict(id: String, path: String, resolution: String) {
        working = true
        let key = ConflictKey(syncID: id, path: path)
        model.call("file.sync.resolve", ["id": id, "path": path, "resolution": resolution]) { result in
            working = false
            switch result {
            case .failure(let failure):
                conflictFailures[key] = ConflictFailure(resolution: resolution, message: model.readable(failure))
            case .success:
                conflictFailures.removeValue(forKey: key)
            }
            load()
        }
    }
}
