// SPDX-License-Identifier: GPL-3.0-only
import Foundation

precondition(OperationMessages.progress("Downloading Magisk 30.7",language:1) == "正在下载 Magisk 30.7")
precondition(OperationMessages.progress("Verifying root",language:0) == "Verifying root")
precondition(OperationMessages.notice("SDK installation complete.",language:1) == "SDK 安装完成。")
precondition(OperationMessages.notice("操作完成",language:0) == "Completed")
let notice = "Magisk GPL source: https://example.invalid/source"
precondition(OperationMessages.progress(notice,language:1) == notice)
precondition(OperationMessages.routeSpeed("0") == nil && OperationMessages.routeSpeed("65") == nil)
precondition(OperationMessages.routeSpeed("nan") == nil && OperationMessages.routeSpeed("64") == 64)
precondition(OperationMessages.error("speed must be between 0 and 64×",language:1) == "路线速度倍率须大于 0 且不超过 64。")
precondition(OperationMessages.error("no such module zip: /tmp/test.zip",language:1) == "找不到模块文件：/tmp/test.zip")
precondition(OperationMessages.error("no such module zip: /tmp/test.zip",language:0) == "no such module zip: /tmp/test.zip")
let stoppedDevice = "Test Pixel is not running; start it first"
precondition(OperationMessages.error(stoppedDevice, language: 1) == "设备“Test Pixel”未运行，请先启动设备。")
precondition(OperationMessages.error(stoppedDevice, language: 0) == stoppedDevice)

// Storage errors identify the product while preserving the actual on-disk folder name.
precondition(OperationMessages.storageError(code: "storage.destination_overlap", message: "", language: 1).contains("miko 模拟器"))
precondition(OperationMessages.storageError(code: "storage.destination_overlap", message: "", language: 0).contains("miko simulator"))
precondition(OperationMessages.storageError(code: "storage.destination_exists", message: "", language: 1).contains("miko 文件夹"))
precondition(OperationMessages.error("the Miko daemon did not start; see /tmp/Miko/log", language: 0) == "the miko simulator daemon did not start; see /tmp/Miko/log")
precondition(OperationMessages.error("Miko SDK is unavailable", language: 1).contains("miko 模拟器 SDK"))

precondition(OperationMessages.error("audio injection requires an available Mac audio input device", language: 1).contains("音频输入设备"))
