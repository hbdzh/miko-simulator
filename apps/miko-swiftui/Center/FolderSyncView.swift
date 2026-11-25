// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI

struct FolderSyncView: View {
    @ObservedObject var model: CenterModel
    let device: Device
    var onPanelClose: ((@escaping () -> Void) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private struct Share: Decodable {
        let shared_dir: String?
        let shared_guest_path: String?
        let shared_mount: String?
    }

    @State private var share: Share?
    @State private var loading = false
    @State private var error: String?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private func t(_ chinese: String, _ english: String) -> String { model.text(chinese, english) }
    private var running: Bool { model.devices.first(where: { $0.id == device.id })?.running ?? device.running }

    private var status: String {
        if !running { return t("设备已停止", "Device stopped") }
        switch share?.shared_mount {
        case "mounted": return t("已挂载 · 双向读写", "Mounted · Read and write")
        case "failed": return t("挂载失败", "Mount failed")
        default: return t("正在等待 Android 存储解锁…", "Waiting for Android storage to unlock…")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("共享文件夹", "Shared folder")).wbFont(WbType.headline)
                Text(device.name).foregroundStyle(.secondary)
            }
            .padding(.horizontal, WbSpace.xl)
            .padding(.vertical, WbSpace.md)
            WbDivider()

            Form {
                LabeledContent("Mac") {
                    Text(share?.shared_dir ?? t("首次启动设备后创建", "Created on first device start"))
                        .textSelection(.enabled)
                }
                LabeledContent("Android") {
                    Text(share?.shared_guest_path ?? "—")
                        .textSelection(.enabled)
                }
                LabeledContent(t("状态", "Status")) {
                    Text(error ?? status)
                        .foregroundStyle(error != nil || share?.shared_mount == "failed" ? Color.red : Color.secondary)
                }
            }
            .formStyle(.grouped)

            WbDivider()
            HStack {
                Button(t("在 Finder 中打开", "Open in Finder")) {
                    if let path = share?.shared_dir {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
                    }
                }
                .disabled(share?.shared_dir == nil)
                Spacer()
                Button(t("关闭", "Close")) {
                    if let onPanelClose { onPanelClose({}) }
                    else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, WbSpace.xl)
            .padding(.vertical, WbSpace.md)
        }
        .frame(width: 580, height: 310)
        .modifier(DeviceSheetGlass())
        .onAppear { load() }
        .onChange(of: running) { _, _ in load() }
        .onReceive(timer) { _ in
            if running && (share?.shared_mount == "waiting" || share?.shared_mount == nil) { load() }
        }
    }

    private func load() {
        guard !loading else { return }
        loading = true
        model.call("device.details", ["device": device.id]) { result in
            loading = false
            do {
                share = try model.decode(result.get(), as: Share.self)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
