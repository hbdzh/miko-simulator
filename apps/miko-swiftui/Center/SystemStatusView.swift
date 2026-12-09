// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI

private struct AndroidActivity: Decodable {
    struct Process: Decodable, Identifiable {
        let pid: Int
        let uid: Int
        let name: String
        let memory_kib: UInt64
        let cpu_seconds: Double
        var id: Int { pid }
    }
    let paused: Bool
    let processes: [Process]
    let memory_total_kib: UInt64?
    let memory_available_kib: UInt64?
}

struct SystemStatusView: View {
    @ObservedObject var model: CenterModel
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var selected = ""
    @State private var activity: AndroidActivity?
    @State private var previous: [Int: Double] = [:]
    @State private var sampledAt: Date?
    @State private var cpu: [Int: Double] = [:]
    @State private var sortCPU = false
    @State private var descending = true
    @State private var selectedPID: Int?
    private func sort(byCPU: Bool) {
        descending = sortCPU == byCPU ? !descending : true
        sortCPU = byCPU
    }
    private func sortedProcesses(_ values: [AndroidActivity.Process]) -> [AndroidActivity.Process] {
        values.sorted { a, b in
            let left = sortCPU ? cpu[a.pid] ?? -1 : Double(a.memory_kib)
            let right = sortCPU ? cpu[b.pid] ?? -1 : Double(b.memory_kib)
            return left == right ? a.pid < b.pid : (descending ? left > right : left < right)
        }
    }
    @State private var busy = false
    @State private var error = ""
    @State private var hostBudget: DeviceBudget?
    @State private var hostBudgetLastRead = Date.distantPast
    @State private var hostBudgetLoading = false
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var running: [Device] { model.devices.filter(\.running) }

    var body: some View {
        VStack(spacing: 0) {
          WorkspaceTitlebar {
              WbWindowHeader(title: t("系统状态", "System Status")) {
                  Picker(t("引擎", "Engine"), selection: $selected) {
                      if running.isEmpty { Text(t("没有运行中的引擎", "No running engines")).tag("") }
                      ForEach(running) { device in Text(model.engineDisplayName(device)).tag(device.id) }
                  }
                  .labelsHidden()
                  .wbDropdownStyle()
                  .frame(maxWidth: 230)
                  .fixedSize(horizontal: true, vertical: false)
              }
          }
          VStack(alignment: .leading, spacing: 14) {
            if let budget = hostBudget {
                HStack(spacing: 12) {
                    Text(t("引擎内存预算", "Engine Memory Budget")).font(.caption.weight(.semibold))
                    Text(budget.budget_percent == 0
                         ? t("未限制 · 已配置 ", "Unlimited · configured ") + DeviceBudget.gigabytes(budget.used_mb)
                         : DeviceBudget.gigabytes(budget.used_mb) + " / " + DeviceBudget.gigabytes(budget.budget_mb))
                    if let usage = budget.devices.first(where: { $0.id == selected }) {
                        Divider().frame(height: 15)
                        Text(t("Mac 进程", "Mac process"))
                        Text(usage.measured_mb.map { DeviceBudget.gigabytes($0) } ?? "—")
                        Text(usage.cpu_percent.map { "CPU \($0)%" } ?? "CPU —")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if let activity {
                if activity.paused {
                    Text(t("引擎处于空闲暂停状态，不会为采样而唤醒。", "The engine is paused and will not be woken for sampling."))
                        .foregroundStyle(.secondary)
                } else {
                    if let total = activity.memory_total_kib, let available = activity.memory_available_kib, total > 0 {
                        let used = total > available ? total - available : 0
                        HStack {
                            Label(t("Android 内存", "Android Memory"), systemImage: "memorychip")
                            AvoSlimProgressBar(value: Double(used) / Double(total))
                                .frame(minWidth: 80)
                            Text(String(format: "%.1f / %.1f GB", Double(used) / 1_048_576, Double(total) / 1_048_576)).monospacedDigit()
                        }
                    }
                    Text(t("Android 进程 · CPU 100% 为一个核心", "Android processes · CPU 100% is one core"))
                        .font(.caption).foregroundStyle(.secondary)
                    List(selection: $selectedPID) {
                        HStack {
                            Text(t("应用 / 进程", "App / Process")).frame(maxWidth: .infinity, alignment: .leading)
                            sortHeader("CPU" + (sortCPU ? (descending ? " ↓" : " ↑") : ""), width: 70) { sort(byCPU: true) }
                            sortHeader(t("内存", "Memory") + (sortCPU ? "" : (descending ? " ↓" : " ↑")), width: 90) { sort(byCPU: false) }
                        }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(sortedProcesses(activity.processes)) { process in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(process.name).lineLimit(1)
                                    Text("PID \(process.pid)").font(.caption2).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Text(cpu[process.pid].map { String(format: "%.1f%%", $0) } ?? "—")
                                    .frame(width: 70, alignment: .trailing).monospacedDigit()
                                Text(String(format: "%.1f MB", Double(process.memory_kib) / 1024))
                                    .frame(width: 90, alignment: .trailing).monospacedDigit()
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            } else if busy { ProgressView() }
            else if running.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "chart.bar.xaxis").font(.system(size: 24)).foregroundStyle(WbColor.textTertiary)
                    Text(t("没有运行中的引擎", "No running engines"))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(WbColor.textPrimary)
                    Text(t("启动引擎后即可查看应用进程和内存。", "Start an engine to view app processes and memory."))
                        .font(.system(size: 12)).foregroundStyle(WbColor.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !error.isEmpty { Text(error).foregroundStyle(WbColor.negative) }
            Spacer(minLength: 0)
          }
          .padding(20)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          WbDivider()
          HStack {
              Spacer()
              Button(t("关闭", "Close")) { if let onClose { onClose() } else { dismiss() } }
                  .buttonStyle(WbPillButtonStyle())
                  .keyboardShortcut(.cancelAction)
          }
              .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 600, minHeight: 440)
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .tint(WbColor.accent)
        .onAppear { selected = running.first { $0.id == model.systemStatusDevice }?.id ?? running.first?.id ?? ""; refresh(); refreshHostBudget() }
        .onChange(of: model.systemStatusDevice) { id in
            if let id, running.contains(where: { $0.id == id }) { selected = id }
        }
        .onChange(of: selected) { _, id in
            if !id.isEmpty, model.systemStatusDevice != id { model.systemStatusDevice = id }
            selectedPID = nil; previous = [:]; sampledAt = nil; activity = nil; error = ""
            refresh()
        }
        .onChange(of: running.map(\.id)) { ids in
            if !ids.contains(selected) { selected = ids.first ?? ""; activity = nil }
        }
        .onReceive(timer) { _ in refresh(); refreshHostBudget() }
    }

    private func refreshHostBudget() {
        guard !hostBudgetLoading, Date().timeIntervalSince(hostBudgetLastRead) >= 10 else { return }
        hostBudgetLastRead = Date()
        hostBudgetLoading = true
        model.call("host.budget") { result in
            hostBudgetLoading = false
            if case .success(let value) = result { hostBudget = try? model.decode(value, as: DeviceBudget.self) }
        }
    }

    private func sortHeader(_ title: String, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(width: width, height: 22, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() {
        guard !selected.isEmpty, !busy else { return }
        let device = selected
        busy = true
        model.call("system.activity", ["device": device]) { result in
            busy = false
            guard device == selected else { return }
            switch result {
            case .failure(let failure): error = failure.localizedDescription; activity = nil
            case .success(let value):
                guard let next = try? model.decode(value, as: AndroidActivity.self) else { return }
                error = ""
                let now = Date()
                if next.paused { previous = [:]; sampledAt = nil; cpu = [:] }
                else {
                    let elapsed = sampledAt.map { now.timeIntervalSince($0) } ?? 0
                    cpu = Dictionary(uniqueKeysWithValues: next.processes.compactMap { process in
                        guard elapsed > 0, let last = previous[process.pid], process.cpu_seconds >= last else { return nil }
                        return (process.pid, (process.cpu_seconds - last) * 100 / elapsed)
                    })
                    previous = Dictionary(uniqueKeysWithValues: next.processes.map { ($0.pid, $0.cpu_seconds) })
                    sampledAt = now
                }
                activity = next
            }
        }
    }
}

final class SystemStatusWindowController: NSWindowController, NSWindowDelegate {
    private weak var model: CenterModel?
    private var appearanceSubscription: AnyCancellable?
    init(model: CenterModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = model.text("系统状态", "System Status")
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.appearance = model.windowAppearance
        window.configureWorkspaceHeader(identifier: "miko.status")
        window.contentMinSize = NSSize(width: 600, height: 440)
        super.init(window: window)
        window.delegate = self
        window.installFrostedContent(NSHostingView(rootView: SystemStatusView(model: model, onClose: { [weak self] in self?.close() })))
        appearanceSubscription = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                guard let self, let model = self.model else { return }
                self.window?.appearance = model.windowAppearance
                self.window?.title = model.text("系统状态", "System Status")
            }
        }
    }
    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) {
        let keepAlive = self
        let closing = window
        let model = self.model
        model?.systemStatusWindow = nil
        model?.syncActivationPolicy(closing: closing)
        DispatchQueue.main.async { _ = keepAlive }
    }
}

extension CenterModel {
    func openSystemStatus(device: String? = nil) {
        systemStatusDevice = device
        if systemStatusWindow == nil { systemStatusWindow = SystemStatusWindowController(model: self) }
        systemStatusWindow?.window?.appearance = windowAppearance
        presentWorkspaceWindow(systemStatusWindow?.window)
    }
}
