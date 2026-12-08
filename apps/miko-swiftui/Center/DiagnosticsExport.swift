// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import UniformTypeIdentifiers

enum DiagnosticsExport {
    static func choose(model: CenterModel, includeAndroidLog: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "miko-diagnostics.zip"
        panel.message = model.text("报告保存在本机，不会自动发送。日志可能包含个人信息，请在分享前检查。", "The report stays on this Mac. Logs may contain personal information; review them before sharing.")
        guard panel.runOwnedModal() == .OK, let destination = panel.url else { return }
        model.call("diagnostics.export", ["destination": destination.path, "include_android_log": includeAndroidLog,
                                          "overwrite": FileManager.default.fileExists(atPath: destination.path)]) { result in
            switch result {
            case .success(let value):
                if (value as? [String: Any])?["partial"] as? Bool == true {
                    model.showToast(model.text("报告已保存；部分 Android 日志未能读取，详情见报告。", "Report saved; some Android logs could not be collected. See the report."))
                } else { model.showToast(model.text("诊断报告已保存。", "Diagnostic report saved.")) }
            case .failure(let error): model.showError(error)
            }
        }
    }
}
