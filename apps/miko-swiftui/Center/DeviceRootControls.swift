// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Root configuration lives beside Root status and diagnostics. Confirmation
/// captures the requested mode and device, independent of later UI selection.
struct DeviceRootControls: View {
    @ObservedObject var model: CenterModel
    let device: Device
    @State private var mode = "none"
    @State private var pending: Change?
    private struct Change: Identifiable {
        let id = UUID()
        let mode: String
    }
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var busy: Bool { model.busy.contains(device.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: WbSpace.sm) {
            LabeledContent(t("目标模式", "Target mode")) {
                Picker("", selection: $mode) {
                    Text(t("无", "None")).tag("none")
                    Text("Shell Root").tag("adb")
                    Text(t("完整 Root", "Full Root")).tag("magisk")
                }.wbDropdownStyle()
                .labelsHidden().frame(width: 170)
                .accessibilityLabel(t("Root 模式", "Root mode"))
                .disabled(!device.stopped || busy)
            }
            Text(device.stopped
                 ? t("更改模式可能需要重启引擎。", "Changing modes may require restarting the engine.")
                 : t("停止引擎后可更改 Root 模式。", "Stop the engine to change its Root mode."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DeviceToolActions {
                Button(t("更改模式…", "Change mode…")) { pending = Change(mode: mode) }
                    .disabled(!device.stopped || busy || mode == device.root.mode)
            }
        }
        .onAppear { mode = device.root.mode }
        .onChange(of: device.root.mode) { mode = $0 }
        .alert(item: $pending) { change in
            let title = t("更改“\(device.name)”的 Root 模式？", "Change the Root mode for “\(device.name)”?")
            let detail = change.mode == "magisk"
                ? t("下次启动时将下载并配置 Magisk，首次启动可能需要较长时间。", "Magisk will be downloaded and configured on the next start; the first start may take longer.")
                : t("更改将在下次启动引擎时生效。", "The change takes effect the next time the engine starts.")
            let action: Alert.Button = change.mode == "none"
                ? .destructive(Text(t("更改", "Change"))) { perform(change) }
                : .default(Text(t("继续", "Continue"))) { perform(change) }
            return Alert(title: Text(title), message: Text(detail), primaryButton: action,
                         secondaryButton: .cancel(Text(t("取消", "Cancel"))))
        }
    }

    private func perform(_ change: Change) {
        guard let current = model.devices.first(where: { $0.id == device.id }), !model.busy.contains(device.id) else { return }
        if current.stopped {
            model.operation("root.set", id: device.id, params: ["mode": change.mode])
        } else {
            model.showError(t("引擎状态已变化，请停止引擎后重试。", "The engine state changed. Stop it and try again."))
        }
    }
}
