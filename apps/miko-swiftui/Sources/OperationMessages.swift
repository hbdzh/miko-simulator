// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum OperationMessages {
    static func routeSpeed(_ value:String) -> Double? {
        guard let speed = Double(value), speed.isFinite, speed > 0, speed <= 64 else { return nil }
        return speed
    }
    static func notice(_ value:String, language:Int) -> String {
        let pairs = [
            ("SDK 安装完成。", "SDK installation complete."),
            ("操作完成", "Completed"),
            ("完整 Root 验证成功。", "Full root verified."),
            ("正在保存录屏…", "Saving recording…"),
            ("正在启动录屏…", "Starting recording…"),
            ("录屏已保存", "Recording saved"),
            ("无法打开截图目录。", "Cannot open the screenshots folder.")
        ]
        if let pair = pairs.first(where: { value == $0.0 || value == $0.1 }) { return language == 0 ? pair.1 : pair.0 }
        return progress(value,language:language)
    }
    static func error(_ value:String, language:Int) -> String {
        let product = language == 0 ? "miko simulator" : "miko 模拟器"
        var value = value
        for (old, suffix) in [("Miko daemon", " daemon"), ("Miko SDK", " SDK"),
                              ("Miko storage", " storage"), ("Miko data directory", " data directory"),
                              ("Miko request", " request"), ("Miko tasks", " tasks")] {
            value = value.replacingOccurrences(of: old, with: product + suffix)
        }
        if value.contains("Avo device ") && (value.hasSuffix("is not running") || value.hasSuffix("is stopped")) {
            return language == 0 ? "The engine has stopped. Start it to continue." : "引擎已停止，请启动后再操作。"
        }
        guard language != 0 else { return value }
        if value.contains("Android could not start because its data partition is full") { return "Android 数据分区已满，引擎无法完成启动。" }
        if value.contains("this image is already installed") { return "此系统镜像已安装。" }
        if value.contains("the available image changed; refresh the image list") { return "可下载镜像已更新，请重新检查后再试。" }
        if value.contains("not enough disk space for the image") { return "磁盘空间不足，无法下载并解压镜像。" }
        if value.contains("could not reach the official Android build service") || value.contains("download failed; check your network and try again") { return "无法连接官方镜像服务，请检查网络后重试。" }
        if value.contains("image checksum did not match the official build") { return "镜像校验失败，请重新下载。" }
        if value.contains("SMS needs a phone number and 1–70 UTF-16 characters") {
            return "请输入仅包含数字（可在开头加 +）的号码，以及不超过 70 个 UTF-16 单元的短信。"
        }
        if value.contains("No active SMS subscription; enable the test SIM first") {
            return "请先设置信号以启用测试 SIM，等待设备完成注册后再模拟接收短信。"
        }
        if value.contains("Android's sensors are not up yet") {
            return "设备的传感器尚未就绪，或当前镜像不支持模拟器传感器控制。请稍后重试。"
        }
        if value.contains("another sensor replay is active") { return "设备上已有其他传感器回放，请先停止后再试。" }
        if value.contains("sensor not present in this image") { return "当前镜像没有此传感器。" }
        if value.contains("sensor did not report a reading") || value.contains("could not read all sensors before replay") { return "无法读取设备传感器，请等待设备启动完成后重试。" }
        if value.contains("sensor replay unavailable") || value.contains("sensor service does not support replay injection") { return "当前镜像不支持传感器回放，或缺少可用的 root shell。" }
        if value.contains("turn off the Mac microphone before playing a file") { return "请先关闭 Mac 实时麦克风，再播放音频文件。" }
        if value.contains("stop microphone file playback before enabling the Mac microphone") { return "请先停止音频文件播放，再启用 Mac 实时麦克风。" }
        if value.contains("microphone audio playback is already running") { return "该设备已有音频文件正在播放。" }
        if value.contains("the Avo runtime does not support device output mute; update the runtime") { return "当前模拟器运行时不支持设备静音，请更新运行时。" }
        if value.contains("device memory budget exceeded:") {
            return "设备内存预算不足，请停止其他设备，或在设置中调整内存预算。\n\(value)"
        }
        if value.contains("this app requires Android API") {
            return "此应用需要更高版本的 Android，当前设备无法安装。\n\(value)"
        }
        if value.contains("but no arm64-v8a code") {
            return "此应用不包含设备所需的 64 位 ARM 原生代码，无法安装。\n\(value)"
        }
        if value.hasPrefix("installation result unknown; check the device before retrying") {
            return "安装结果无法确认，请先检查设备中的应用状态，再决定是否重试。\n\(value)"
        }
        if value.contains("staged APK cleanup failed") {
            let outcome = value.hasPrefix("APK installed") ? "APK 已安装，但临时文件清理失败。" : "APK 安装未确认成功，临时文件清理失败。"
            return "\(outcome)\n\(value)"
        }
        let stoppedSuffix = " is not running; start it first"
        if value.hasSuffix(stoppedSuffix) {
            let name = String(value.dropLast(stoppedSuffix.count))
            return "设备“\(name)”未运行，请先启动设备。"
        }
        let exact = [
            "Android ID must be 16 hexadecimal digits":"Android ID 必须为 16 位十六进制字符。",
            "changing Android ID requires a rooted device":"修改 Android ID 需要在设备设置中启用完整 Root。",
            "Android ID helper is missing from the application bundle":"应用中缺少 Android ID 工具，请重新安装 miko 模拟器。",
            "audio injection requires an available Mac audio input device":"音频注入需要 Mac 上有可用的音频输入设备。",
            "could not check the Mac's audio input devices":"无法检查 Mac 的音频输入设备。",
            "this needs root: set the device's root mode to adb (Shell root) or magisk (Full root)":"此功能需要 Root，请将设备设为 Shell Root 或完整 Root。",
            "on-device helper: this image's kernel has no netem (CONFIG_NET_SCH_NETEM)":"此系统镜像的内核不支持网络丢包模拟。",
            "on-device helper: no interface has a default route (is Wi-Fi or mobile data on?)":"没有可用的默认网络接口，请检查 Wi-Fi 或移动数据。",
            "UI preview: this operation requires a real device connection.":"界面预览无法执行此操作，请连接真实设备。",
            "speed must be between 0 and 64×":"路线速度倍率须大于 0 且不超过 64。",
            "no track, route or way points in the file":"文件中没有有效的路线或坐标点。",
            "root.module.install needs a Full-root (Magisk) device":"安装模块需要完整 Root（Magisk）设备。",
            "give either cert or all":"请选择要移除的证书。",
            "The existing configuration must be a JSON object.":"现有配置必须是 JSON 对象。",
            "The existing mcpServers value must be a JSON object.":"现有的 mcpServers 必须是 JSON 对象。",
            "Codex CLI was not found. Install Codex or add its CLI to PATH.":"未找到 Codex 命令行工具。请安装 Codex 或将其命令行工具加入 PATH。",
            "The existing WorkBuddy configuration must be a JSON object.":"现有 WorkBuddy 配置必须是 JSON 对象。",
            "The existing WorkBuddy mcpServers value must be a JSON object.":"现有 WorkBuddy 的 mcpServers 必须是 JSON 对象。",
            "Enter the path to the miko command.":"请输入 miko 命令路径。"
        ]
        if let text = exact[value] { return text }
        let prefixes = [
            ("no such module zip: ", "找不到模块文件："),
            ("no such certificate file: ", "找不到证书文件："),
            ("not a PEM or DER X.509 certificate: ", "证书格式无效，请选择 PEM 或 DER X.509 证书："),
            ("installing the module: ", "安装模块失败："),
            ("no route is playing on ", "没有正在播放的路线：")
        ]
        for (prefix, translation) in prefixes where value.hasPrefix(prefix) { return translation + value.dropFirst(prefix.count) }
        return "操作失败：" + value
    }

    static func storageError(code: String?, message: String, language: Int) -> String {
        if let code {
            switch code {
            case "storage.env_override":
                return language == 0
                    ? "MIKO_HOME is set in the environment; unset it before changing the data folder."
                    : "当前设置了 MIKO_HOME 环境变量，请先取消该变量后再更改数据目录。"
            case "storage.destination_exists":
                return language == 0
                    ? "The chosen folder already contains a miko folder. Choose another folder."
                    : "所选目录下已存在 miko 文件夹，请选择其他位置。"
            case "storage.destination_overlap":
                return language == 0
                    ? "The chosen folder cannot overlap the current miko simulator storage directory."
                    : "目标目录不能与当前 miko 模拟器存储目录重叠。"
            case "storage.insufficient_space":
                return language == 0
                    ? message
                    : "目标磁盘空间不足：\(message)"
            case "storage.missing_qemu_img":
                return language == 0
                    ? "qemu-img was not found; install or configure an Android SDK before migrating device disks."
                    : "未找到 qemu-img 工具，无法校验设备磁盘镜像；请先安装或配置 Android SDK。"
            case "storage.devices_active":
                return language == 0
                    ? "One or more devices are still running or have open files. Stop all devices and try again."
                    : "仍有设备处于运行状态或磁盘文件被占用，请先停止所有设备后重试。"
            case "storage.incomplete_snapshot":
                return language == 0
                    ? "An incomplete snapshot was found. Boot and cleanly save or remove it before migrating."
                    : "发现不完整的快照文件，请先启动设备并完整保存或清理异常快照后再迁移。"
            case "storage.symlink_unsupported":
                return language == 0
                    ? "Symbolic links inside the data directory cannot be migrated automatically."
                    : "数据目录中包含符号链接，暂不支持自动迁移。"
            case "storage.quit_timeout":
                return language == 0
                    ? "The background service did not exit cleanly in time. Try again."
                    : "后台服务未在预期时间内退出，请重试。"
            default:
                break
            }
        }
        return Self.error(message, language: language)
    }
    static func progress(_ value:String, language:Int) -> String {
        guard language != 0 else { return value }
        let known = [
            "Resolving the Magisk release":"正在准备 Magisk 安装包",
            "Using bundled Magisk":"正在使用内置 Magisk",
            "Installing the Magisk app":"正在安装 Magisk 应用",
            "Setting up Magisk's environment":"正在配置 Magisk 环境",
            "Stopping before the cold boot":"正在安全停止设备，准备冷启动",
            "Cold booting":"正在冷启动设备",
            "Rebooting":"正在重启设备",
            "Granting the adb shell su access":"正在授予 shell root 权限",
            "Verifying root":"正在验证 Root 权限",
            "su didn't answer as root; cold booting once more":"Root 暂未响应，正在再次冷启动",
            "Play Store: open the Magisk app to finish its setup, then grant root to Shell":"请在设备中打开 Magisk 完成设置，然后为 Shell 授权",
            "Saving memory and disk":"正在保存内存和磁盘状态",
            "Preparing to stop":"正在准备停止引擎",
            "Staging APK":"正在传输 APK",
            "Installing APK":"正在提交给 Android",
            "Reading the app bundle":"正在读取分包",
            "Installing the app bundle":"正在提交分包给 Android",
            "Copying OBB data":"正在复制应用资源",
            "Starting emulator":"正在启动模拟器",
            "Preparing Avo disks":"正在准备引擎磁盘",
            "Starting the Avo device":"正在启动 Android",
            "Starting the Avo device with Magisk Root":"正在启动 Android 并加载 Magisk Root",
            "Playing GPS route":"正在播放 GPS 轨迹",
            "GPS route paused":"GPS 轨迹已暂停",
            "Connecting emulator control":"正在连接模拟器控制通道",
            "Waiting for Android boot":"正在等待 Android 系统启动",
            "Booted":"引擎已就绪",
            "Stopping background service":"正在停止后台服务",
            "Stopping devices and background service":"正在停止设备和后台服务",
            "Copying and verifying storage":"正在复制并校验存储数据",
            "Copying and verifying device data":"正在复制并校验设备数据",
            "Switching data location":"正在切换数据目录",
            "Cleaning up previous data":"正在清理原数据目录"
        ]
        if let translated = known[value] { return translated }
        let slowSuffix = "; slow when the Mac is busy)"
        if value.hasSuffix(slowSuffix), let openParen = value.lastIndex(of: "(") {
            let base = String(value[..<openParen]).trimmingCharacters(in: .whitespaces)
            let secs = String(value[value.index(after: openParen)..<value.endIndex])
                .replacingOccurrences(of: slowSuffix, with: "")
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: " s", with: " 秒")
            if let baseZh = known[base] {
                return "\(baseZh)（已等待 \(secs)，高负载下可能较慢）"
            }
        }
        for (prefix, translated) in [("Downloading Magisk ","正在下载 Magisk "), ("Patching the ramdisk for Magisk ","正在修补 Magisk 启动镜像 "),
                                     ("Downloading ","正在下载 "), ("Verifying ","正在验证 "),
                                     ("Extracting ","正在解压 "), ("Done ","已完成 ")] {
            if value.hasPrefix(prefix) { return translated + value.dropFirst(prefix.count) }
        }
        return value // Keep URLs, licence notices and unknown diagnostics intact.
    }
}
