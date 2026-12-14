# 洁净室开发规则

本项目重新实现 Genymotion Desktop 公开功能的*行为*，不得从其代码或不打算继承许可的 GPL 代码派生实现。

## 允许参考的来源

| 来源 | 用途 |
|---|---|
| Genymotion 公开文档（docs.genymotion.com、genymotion.com/pricing、/features） | 功能列表、用户可见行为、CLI 命令名称和退出码语义 |
| AOSP 模拟器公开协议（SDK 附带的 `emulator_controller.proto`、`snapshot_service.proto`） | gRPC API；据此生成代码（Apache-2.0） |
| AOSP 模拟器源码（`platform/external/qemu`） | 独立许可的模拟器构建及源码记录；不得将 GPL 代码复制到 Apache 许可的 crate 中，发行须通过下述检查。 |
| developer.android.com 模拟器文档（命令行、控制台、AVD 管理） | 参数、控制台命令及 config.ini 键 |
| 用户机器上运行的 Android SDK 工具（`sdkmanager`、`avdmanager`、`adb`、`emulator`） | 观察行为和输出 |
| Magisk 和 rootAVD 脚本（GPL-3.0） | **只读**，了解公开记录的 ramdisk 布局；不得复制或翻译代码。 |
| avdroot（MIT） | 可参考并移植，但须在 `NOTICE` 中注明来源。 |
| 公开规范（cpio newc、gzip、lz4 legacy、xz） | 格式实现 |

## 禁止事项

- 反编译、反汇编、提取字符串或以其他方式检查 Genymotion 的二进制文件、安装包、镜像或网络流量。
- 向 Apache-2.0 crate 复制或逐行翻译 GPL 代码（Magisk、rootAVD）。
- 在未履行源码与许可证记录义务前，不得擅自捆绑或再发行未审核的系统镜像、运行时或闭源 SDK。标准轻量版仍严格禁止打包 Android 系统镜像（`cargo xtask release --scan` 检查）；内置镜像离线版仅允许打包经过校验的官方 AOSP Android 15 Cuttlefish arm64 构建 `13455678`（`BP1A.250505.005`，API 35），须在 `NOTICE` 与下表记录其构建出处及 AOSP / GKI 内核源码获取方式。可以将固定哈希的官方 Magisk APK 作为独立 GPL 组件捆绑，附上许可证、署名以及获取对应源码的说明；不得将 GPL 代码复制进 Apache 许可的 crate。只有在核实并记录模拟器和 platform-tools 二进制文件的准确来源、适用的组件许可证、对应源码义务和声明后，才能捆绑它们；未经审核的运行时不得公开再发行。
- 在产品或网站的任何位置使用 Google、Android 或 Genymotion 标志。

<a id="log"></a>

## Log

Record any non-obvious source you used, so provenance can be audited later.

| Date | Stream | Source | What it informed |
|---|---|---|---|
| 2026-12-05 | 内置镜像离线版 | 官方 AOSP Android Build (`androidbuild-pa.googleapis.com/v4`) `aosp_cf_arm64_only_phone-userdebug` 构建 `13455678`（`BP1A.250505.005`、Android 15、API 35、`aosp_cf_arm64_only_phone-img-13455678.zip`、MD5 `73780ffc96bc2419ead14a21c3682974`），AOSP 与 Linux/GKI 内核源码见 `https://android.googlesource.com` / `https://source.android.com`。 | 由维护者授权随内置镜像离线版（`miko-simulator-<ver>-android15-arm64.dmg`）附带于 `Contents/Resources/bundled-image/`，首次启动离线释放到用户镜像目录；标准版继续由 `cargo xtask release --scan` 禁止携带任何系统镜像。 |
| 2026-12-12 | Avo v1.1.2 与 RootCanal | [Avo v1.1.2](https://github.com/nizwar/avo/releases/tag/v1.1.2) `8758854f168bcc1f13e9988e3177d2f03407994a`（`Avo-1.1.2-b129.dmg` SHA-256 `978907566060b03483a93dc8b3a20d268912994f6254738ed895019818ddcbf8`）。 | 从源码构建 avo-vmm，沿用输出静音补丁。图形库与 RootCanal `avo.2` 取自同版发行包，保留随附许可。RootCanal 上游提交仍为 `574dc62546e0adcfacb6d6df4776f9d4f24d32d8`。 |
| 2026-12-09 | Avo v1.1.1 与 RootCanal | [Avo v1.1.1](https://github.com/nizwar/avo/releases/tag/v1.1.1) `60fbf33e98bb8402ab76e163642eb66ef711e9de`（`Avo-1.1.1-b127.dmg` SHA-256 `1fdea232d044f50a475bb63d5f413c6837209ae93afb98ee537fc0ee01e2bbc0`）及其中内含的 RootCanal（commit `574dc62546e0adcfacb6d6df4776f9d4f24d32d8`）源码/构建许可。 | 升级基线至 Avo v1.1.1（修复开发者选项冻结与 OEM 锁 HAL 响应），并在打包阶段携带 `rootcanal` 及蓝牙许可声明；后续参考 Avo Apache-2.0 `MacBluetooth` / `BLEProxyChip` / `GATTServer` / `FrameBridge` / `HostAgent` 完善 BLE 桥接、剪贴板保护与后台帧拷贝。 |
| 2026-11-25 | Avo 独立打包 | [Avo v1.1.0](https://github.com/nizwar/avo/releases/tag/v1.1.0) `23fbb0d22dec815c84d704d91c76b6a4406d7bbc` 的源码和发行版图形库。[Android SDK Platform-Tools 37.0.0](https://developer.android.com/tools/releases/platform-tools) 的 macOS 归档。 | 从源码构建 VMM，保留上游图形库许可证以及 platform-tools NOTICE。自动打包输入和归档哈希见 `.github/actions/prepare-avo-runtime/action.yml`。 |
| 2026-11-25 | Avo 设备 Root | Avo Apache-2.0 的 `MagiskRoot.swift`、`HostAgent.swift`，以及 BSD-3-Clause 的 `avo-vmm --init-boot` 接口。 | 在设备内调用经校验的 Magisk 官方 APK 的修补脚本，并从设备专属 `init_boot` 启动。 |
| 2026-11-24 | Avo M1 | Avo 的 Apache-2.0 宿主实现 `FrameBridge.swift`、`SharedMemory.swift`、`ADBAuthGate.swift`，以及 `avo-vmm` 的公开控制与共享帧协议 | 移植共享帧读取、IOSurface 布局和 ADB 握手，使用本机安装的 Avo 运行时。 |
| 2026-11-24 | Avo M2 | Avo 的 BSD-3-Clause 引擎 `vmm/src/sparse.rs` 和 `virtio/input.rs` 的公开输入协议 | 准备 Android sparse 镜像的 raw 模板并使用 Avo 虚拟手柄状态格式。 |
| 2026-11-25 | Avo M3 修复 | Avo 的 Apache-2.0 `guest/clipboard/src/com/avodroid/clipboard/Main.java` | 参考 IClipboard 接口，生成只负责设置 Android 剪贴板的小型 DEX。源文件和构建脚本位于 `crates/miko-backend/guest/`，日常 Rust 构建直接嵌入 DEX。 |
| 2026-11-25 | Avo P0 | Avo 的 `DisplayView.swift`、`HostAgent.swift`、`FrameBridge.swift`、`guest/clipboard` 和 `guest/bridge-agent`，以及 Android 的 [ClipboardService](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/android16-release/services/core/java/com/android/server/clipboard/ClipboardService.java) 和 [UiAutomation](https://android.googlesource.com/platform/frameworks/base/+/master/core/java/android/app/UiAutomation.java) | 适配 Mac 编辑快捷键、daemon 共享内存抓帧和独立 vsock Guest Helper。日常 Rust 构建直接嵌入配套 DEX 和 arm64 JNI 库，源文件及再生成脚本在 `crates/miko-backend/guest/`。 |
| 2026-11-25 | Avo P2 | Avo 的 `engine/hvf/vmm/src/gnss.rs`、`camera.rs`、`CameraFeed.swift`、`MacState.swift` 和 `guest/macstate` | 调用原生 GNSS 和相机控制协议，复用 Android 系统语言更新方式。 |
| 2026-11-26 | Avo 工具箱 | Avo 的 `MacState.swift`、`CameraFeed.swift`、`GuestFingerprints.swift` 与 `engine/hvf/vmm/src/control.rs` | 复用电池覆盖、Mac 摄像头采集、AOSP 虚拟指纹及摇动命令。 |
| 2026-11-25 | Avo Guest HAL | Apache-2.0 的 `GuestComposer.swift` 和 `GuestCamera.swift` | 移植上游针对 AOSP Cuttlefish `16644040` 的兼容修复。仅在原文件和修复副本的 SHA-256 均匹配时挂载副本，挂载随本次 VM 运行结束。 |
| 2026-11-27 | Android 16 外部相机 | Google 官方 AOSP Cuttlefish 构建 `16644040` 的外部相机 APEX，以及 AOSP 外部相机 HAL | 运行时从官方构建归档按需下载并校验组件，仅在设备内启动服务；不在 miko 中分发 Android 系统镜像。已按已知库哈希应用 Avo 的前后方向适配。 |
| 2026-11-25 | 逻辑显示坐标 | AOSP [LogicalDisplay](https://android.googlesource.com/platform/frameworks/base/+/61f01fe56bd8464acf3141212371a9176f3d6c9b/services/core/java/com/android/server/display/LogicalDisplay.java) | 按 Android 的居中显示区域将逻辑控件坐标投影到 scanout。 |
| 2026-12-01 | 客体蓝牙 | Avo 的 `GPURenderer.swift`、`HostAgent.swift` 和 VMM 的 `bluetooth.rs` | 使用公开的 `--bluetooth` 参数接入 Root Canal 或 Android SDK 的 netsimd，依据 VMM 的 HCI 事件处理缺少控制器的启动。 |
| 2026-11-25 | Avo P1 | Avo 的 Apache-2.0 `SharedFolderBridge.swift`、`PackageInspector.swift` 和 `InstallPipeline.swift` | 移植 `avo_shared` 在 Android 媒体存储的挂载方式，复用 miko 的 ZIP、二进制 manifest 和 ADB 安装工具完成分包选择和 OBB 安装。 |
| 2026-11-25 | Android 共享存储 | AOSP vold 的 [Utils.cpp](https://android.googlesource.com/platform/system/vold/+/master/Utils.cpp) 和 [EmulatedVolume.cpp](https://android.googlesource.com/platform/system/vold/+/refs/heads/main/model/EmulatedVolume.cpp)，以及隔离 VM 的挂载检查 | 对使用独立底层存储视图的镜像补齐 `avo_shared` 的绑定，维持 Android 的 FUSE 访问路径。 |
| 2026-11-25 | Avo P1 录屏 | Avo 的 Apache-2.0 `ScreenRecorder.swift`、`RecordingAudio.swift` 和 `CaptureAudio.swift`，以及 `virtio/sound/tap.rs` 的公开共享内存布局 | 复用 Metal 帧和 virtio-snd 音频的宿主时钟，使用 AVAssetWriter 输出 MP4。 |
| 2026-11-25 | Avo 无窗口录屏与手柄反馈 | miko 的 `AvoPlayerView` 和 `AvoScreenRecorder`，官方 [Android uinput 命令说明](https://android.googlesource.com/platform/frameworks/base/+/41e385456d614ee0f80d756cebe7cbbffd1d3980/cmds/uinput/README.md)，Avo 公开的 Xbox 输入布局。 | 复用 Metal 编码路径生成 MP4，沿用 Xbox 按键与轴布局，为虚拟手柄启用 `FF_RUMBLE`。 |
| 2026-11-25 | Avo P1 输入与画质 | Avo 的 Apache-2.0 `EngineGamepad.swift` 和 `HostAgent.swift`，以及引擎 `display` 公开控制命令 | 通过 Android 的 virtio_input 驱动绑定虚拟手柄，由 scanout 布局反馈确认原地分辨率更新。 |
| 2026-11-23 | Gamepad native host | macOS SDK 的 GameController、CoreHaptics 和 IOKit 公开接口；Android SDK `uinput` 反馈 | 使用单一 GameController 输入源和物理震动输出；IOKit 仅用于匹配手柄身份元数据。真实手柄和游戏兼容性尚未验证。 |
| 2026-11-23 | Gamepad follower | Android 36 临时模拟器、SDK `InputDevice` / `Vibrator` API、播放器桥跟随端实现 | 验证跟随端 `uinput` 注册、按键与摇杆状态及震动启停输出；物理手柄驱动没有参与验证。 |
| 2026-11-23 | Gamepad uinput | Android SDK `uinput` 公开命令及 Android 36 临时模拟器运行结果 | 独立验证虚拟手柄的按键、轴与震动启停事件；主控原生转发已接入，真实手柄驱动尚未接入。 |
| 2026-11-23 | Gamepad feedback | macOS SDK 的 `GameController` / `CoreHaptics` 公开接口，以及独立 Swift 编译探测 | 确认目标 SDK 可以编译手柄输入、电量和震动接口调用；本机未检测到手柄，未验证这些接口的设备行为。 |
| 2026-11-23 | Gamepad feedback | macOS SDK 的 `ForceFeedback.framework` 公开头文件和本机只读 `FFIsForceFeedback` 探测 | 接口可调用，但本机没有返回支持力反馈的 HID 设备；尚不能确认具体手柄能否使用该路径。 |
| 2026-11-23 | Gamepad battery | macOS `ioreg` 的本机只读输出；现有 gilrs 控制器名称和 VID/PID | 读取系统公开的 `BatteryPercent`，仅在设备身份和注册表条目均唯一匹配时显示；未使用第二个手柄输入源。 |
| 2026-11-23 | Gamepad feedback | 公开的 Android [`uinput` 命令说明](https://android.googlesource.com/platform/frameworks/base/+/82b08385c0041701acffb86b55bf6b19b5ffc531/cmds/uinput/README.md)、Android SDK 的 `InputDevice` / `Vibrator` API，以及 Android 36 临时模拟器中的独立反馈探测 | 注册支持 `FF_RUMBLE` 的 `uinput` 设备并发起一次模拟震动；宿主端观察到 `vibrating` 的开始和停止通知。现有 `hid` 设备及真实手柄驱动未参与该探测。 |
| 2026-11-23 | Gamepad feedback | 本地 `gilrs-core` 0.6.8 macOS 后端；Android 36 临时模拟器的 `adb shell dumpsys input` 与 `cmd vibrator_manager help`；公开的 Android [输入设备分类](https://android.googlesource.com/platform/frameworks/native/+/22092af9a0f3582153840f2c829d256bac6c618b/services/inputflinger/reader/include/EventHub.h)和 [hid 输出处理](https://android.googlesource.com/platform/frameworks/base/+/bec242aca086d693f7d21ed68fe72e835dacedaa/cmds/hid/src/com/android/commands/hid/Device.java)（仅用于评估，未移植代码） | macOS gilrs 电量与力反馈能力及 Android 虚拟手柄震动回传的当前限制。 |
| 2026-11-17 | Integration | Upstream Jidr Apache-2.0 [v0.7.0](https://github.com/jidr-dev/jidr/tree/v0.7.0) and [recording audio](https://github.com/jidr-dev/jidr/commit/13e3b79d84378829728e5ce1ac6a8ff253bdd806) | Ported and adapted network shaping, device IDs, sync, gamepad, ZIP classification and recording audio. GUI is independently adapted to SwiftUI. |
| 2026-10-13 | A | SDK `emulator/lib/emulator_controller.proto`, `snapshot_service.proto` (emulator 35.6.11) | gRPC bindings (`jidr-proto`) |
| 2026-10-13 | C | `man 5 cpio` (newc), the Linux kernel's initramfs buffer-format doc, RFC 1952 (gzip), the lz4 frame-format doc (legacy frame), the `.xz` format spec; the local SDK `ramdisk.img` files, read-only, decompressed with the `lz4`/`gzip` CLIs to observe the layout | `jidr-cpio` (Phase 9b) |
| 2026-10-14 | C | Magisk's `scripts/boot_patch.sh` (read-only, GPL) and avdroot's `internal/{magisk,cpio,adb}` (MIT) — the documented ramdisk entries (`init` → `magiskinit`, `overlay.d/sbin/{magisk,stub,init-ld}.xz`, `.backup/.magisk`), the payload/ABI layout inside the APK, the `/data/adb/magisk` environment, and the su-policy grant (`magisk --sqlite`). avdroot's algorithm is ported with attribution in `NOTICE`; no GPL code was copied. | `jidr-root` Magisk mode (Phase 9d) |
| 2026-10-15 | C | Magisk v30.7 `app/core` `Config.kt`, `SuRequestHandler.kt`, `PreferenceConfig.kt` and `native/src/core/su/db.rs` (read-only, GPL) — learned that the superuser "automatic response" is the SharedPreferences key `su_auto_response` (values `0` prompt / `1` deny / `2` allow), not a `magisk --sqlite` `settings` row; the native `uid_granted_root` only consults per-uid `policies`. No GPL code was copied. | `jidr-root` `root.auto_grant` (G15) |
| 2026-11-02 | B | `emulator_controller.proto` comments on `Touch.x`/`y` ("physical location on the screen") and `ImageFormat.rotation`; a temp tablet AVD with `pointer_location` on and `dumpsys input`, read over `adb` | Player touches are sent in unrotated panel pixels, mapped through the frame's rotation (#51) |
| 2026-11-04 | C | The Android emulator's public command-line docs (`-writable-system`) and AOSP's public adb and `fs_mgr` overlayfs docs (`adb remount`, `adb enable-verity`, the reboot the first remount asks for) | `jidr-root` `root.writable_system` (#25) |
| 2026-11-04 | B | `emulator_controller.proto` comments on `injectAudio`, `AudioPacket` and `AudioFormat` (U8/S16, mono/stereo, the ~300 ms buffer, format honoured on the first packet only, `MODE_REAL_TIME` experimental, `INVALID_ARGUMENT` / `FAILED_PRECONDITION`); Microsoft's public RIFF/WAVE and `WAVEFORMATEXTENSIBLE` format docs | `audio.inject` / `audio.stop` and the WAV parser in `jidr-backend` (#70) |
| 2026-11-15 | C | Upstream Jidr Apache-2.0 [fix #78](https://github.com/jidr-dev/jidr/commit/73b855d47172d759ec3e5a0da9af967306e690e0), citing AOSP Wi-Fi shutdown and buffered storage behavior | Android shutdown before Root cold boots, adapted to Plus lifecycle handling |
| 2026-11-15 | C | Upstream Jidr Apache-2.0 [Magisk base support](https://github.com/jidr-dev/jidr/commit/22b10e2b3234dbcf33d07b1a520b50a28e0936a7) | Pool bases and isolated clone ramdisks, with local ownership checks |
| 2026-11-15 | C | Upstream Jidr Apache-2.0 [on-device helper](https://github.com/jidr-dev/jidr/commit/6f3f9a0364d6db770b4d41ceeb1c58e2fbc90d73) and [network shaping](https://github.com/jidr-dev/jidr/commit/0a0aba92743a9210943068889f07974f3991e1c8) | Rooted guest helper and outgoing packet-loss control |
| 2026-11-09 | B | Android SDK emulator's public Apache-2.0 `emulator/lib/snapshot.proto` (`Snapshot.images`, `Image.path`, and `Snapshot.launch_parameters`); locally observed `qemu-img info --backing-chain` and an isolated temporary AVD snapshot | Lossless snapshot path relocation and staged QCOW2 verification; no emulator binary inspection. |
| 2026-11-16 | Snapshot investigation | AOSP public [`snapshot_service.proto`](https://android.googlesource.com/platform/tools/base/+/studio-master-dev/emulator/proto/snapshot_service.proto); isolated emulator save/restore observations. AOSP QEMU [`savevm.c`](https://android.googlesource.com/platform/external/qemu/+/emu-master-dev/migration/savevm.c) and [`Quickboot.cpp`](https://android.googlesource.com/platform/external/qemu/+/refs/heads/aosp-emu-30-release/android/android-emu/android/snapshot/Quickboot.cpp) were also consulted in error, outside the allowed source list; no implementation code was copied or translated. | Diagnose quick-boot snapshot storage and recovery; implementation-file contents must not be used to implement a fix. |

| 2026-11-10 | SwiftUI validation | Magisk public [developer guide](https://topjohnwu.github.io/Magisk/guides.html) (module metadata and removal marker); no source code copied | An empty isolated test module and its removal after reboot. |
| 2026-11-10 | Storage validation | QEMU public [qemu-img documentation](https://www.qemu.org/docs/master/tools/qemu-img.html) (check exit codes and leak-only repair); no source code copied | Diagnose an isolated disk-image copy without changing the original; leak-only findings remain a migration stop. |
| 2026-11-20 | B | Android Emulator's public `EmulatorStatus.guestConfig` in `emulator_controller.proto` and an isolated Apple Silicon build from AOSP | A patched emulator reports its audio input fallback through `getStatus` so miko can inject audio without a host microphone. |
| 2026-11-20 | Audio playback | Public AOSP emulator source at `5e5120287952` and isolated Android 36 playback on 44.1 kHz HDMI | Updated the standalone local emulator to preserve the CoreAudio output buffer size on short writes and refill playback every 5 ms. |
| 2026-11-25 | Avo 桌面融合 | 本地 Apache-2.0 Avo 源码的 HostAgent、MenuBarController、ShimBuilder、GuestLinkPolicy、guest/clipboard 和 guest/links | 复用辅助显示热插拔、触摸绑定、菜单栏入口、Dock App Shim 及 Android 通知和网页 Intent 机制。 |
| 2026-11-26 | Avo GPS 与网络工具 | 本地 Avo 的 LocationCenter、LocationRoute、RoutePlayback、GuestWiFi、NetworkSpeed 和 VMM 的 GNSS、链路控制协议 | 使用 Avo 的路线时间与步行节奏、GNSS 注入、VirtWifi、虚拟蜂窝和限速。丢包与 DNS 故障通过隔离 Android 的 tc/netem 实现。 |
| 2026-11-26 | Avo 媒体控制 | Avo Apache-2.0 的 `guest/clipboard/src/com/avodroid/clipboard/Media.java` 和 `host/AvoDaemon/MacNowPlaying.swift` | 监听 Android 媒体会话并将当前设备的播放信息与控制连接到 macOS。 |
| 2026-11-26 | Avo 实时麦克风 | Avo `VMMEngine.swift` 和 VMM 的公开 `microphone on/off` 控制命令 | 分设备控制 Mac 麦克风，并由前台应用请求系统权限。 |
| 2026-11-26 | 屏幕翻译 | Avo Apache-2.0 的 `ScreenTextEngine.swift` 和 `ScreenTranslation.swift` | 使用 Vision 识别窗口画面文字，通过 Apple Translation 翻译并在对应窗口覆盖显示。 |
| 2026-11-26 | 安装、状态和组件 | Avo Apache-2.0 的 `PackageInspector.swift`、`GuestActivity.swift`、`guest/widgets` 和 `DiagnosticsReport.swift` | 安装前检查最低 Android API 与 ARM64 代码；按需采样 Android 进程；移植 Android 组件宿主；导出本地诊断报告。 |
| 2026-11-27 | Android 短信注入 | [AOSP SmsDispatchersController](https://android.googlesource.com/platform/frameworks/opt/telephony/+/refs/heads/main/src/java/com/android/internal/telephony/SmsDispatchersController.java) | 通过 Android 电话服务注入 class 1 测试短信。 |
| 2026-11-27 | Android 模拟来电 | [Android ConnectionService](https://developer.android.com/reference/android/telecom/ConnectionService) | 使用系统 Telecom 服务创建测试来电，不涉及真实蜂窝通话。 |
| 2026-11-27 | Avo 设备构建属性 | 项目已有 Apache-2.0 [crates/miko-root/src/props.rs](https://github.com/hbdzh/miko-simulator/blob/8afa02ea5dad7c8dc424cb324b4d13697db69b94/crates/miko-root/src/props.rs) 和 [Magisk 模块指南](https://topjohnwu.github.io/Magisk/guides.html) | 根据设备独立的 Magisk 模块配置构建属性，冷启动时生效。 |
| 2026-11-27 | Magisk 模块安装 | 项目已有 Apache-2.0 [crates/miko-root/src/flash.rs](https://github.com/hbdzh/miko-simulator/blob/8afa02ea5dad7c8dc424cb324b4d13697db69b94/crates/miko-root/src/flash.rs)、[crates/miko-root/src/magisk/mod.rs](https://github.com/hbdzh/miko-simulator/blob/8afa02ea5dad7c8dc424cb324b4d13697db69b94/crates/miko-root/src/magisk/mod.rs) 和 [Magisk 模块指南](https://topjohnwu.github.io/Magisk/guides.html) | 检查模块清单，通过设备内 Magisk 安装并在下一次启动加载。 |
| 2026-11-27 | Avo 系统 CA 证书 | 项目已有 Apache-2.0 [crates/miko-root/src/cacerts/mod.rs](https://github.com/hbdzh/miko-simulator/blob/8afa02ea5dad7c8dc424cb324b4d13697db69b94/crates/miko-root/src/cacerts/mod.rs)、[Android Conscrypt 文档](https://source.android.com/docs/core/ota/modular-system/conscrypt) 和 [Magisk 模块指南](https://topjohnwu.github.io/Magisk/guides.html) | 为单台 Root 设备配置证书，并在 Zygote 的挂载命名空间验证证书库。 |
| 2026-11-27 | Avo Root 自动授权 | 项目已有 Apache-2.0 [crates/miko-root/src/magisk/auto_grant.rs](https://github.com/hbdzh/miko-simulator/blob/8afa02ea5dad7c8dc424cb324b4d13697db69b94/crates/miko-root/src/magisk/auto_grant.rs) | 读写指定设备的 Magisk 自动响应偏好，保留其他偏好与已有应用授权。 |
| 2026-11-27 | Cuttlefish 镜像下载 | [Android Cuttlefish 官方指南](https://source.android.com/docs/devices/cuttlefish/get-started)、本地 Avo Apache-2.0 `AndroidBuildAPI.swift` 与 `scripts/fetch-cuttlefish.sh` | 运行时从 Google Android Build 下载 ARM64 镜像并校验；软件包不包含系统镜像。 |
| 2026-11-27 | 设备输出静音 | Avo BSD-3-Clause `engine/hvf/vmm/src/virtio/sound.rs` 和 `control.rs` | 经维护者授权扩展 VMM 输出音量控制，在队列启动前设置静音，保留麦克风和录屏音轨。 |
| 2026-12-01 | Metal 超时恢复 | [MoltenVK 1.4.0 命令队列处理](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.0/MoltenVK/MoltenVK/GPUObjects/MVKQueue.mm#L206-L245) 和本机 Metal 超时日志 | 启动 VMM 时启用 MoltenVK 的可恢复设备错误处理。 |
