<div align="center">

<img src="assets/brand/app-icon-512.png" width="88" alt="miko 模拟器图标">

# miko 模拟器

**在 Mac 上直接打开 Android 应用和游戏。**

面向 Apple Silicon 的开源 Android 模拟器。支持独立窗口、应用分身、多开同步和键位映射。

**[下载轻量版](https://github.com/hbdzh/miko-simulator/releases/download/v0.18.0/miko-simulator-0.18.0-arm64.dmg)**　·　**[下载 Android 15 离线版](https://github.com/hbdzh/miko-simulator/releases/download/v0.18.0/miko-simulator-0.18.0-android15-arm64.dmg)**

[v0.18.0](https://github.com/hbdzh/miko-simulator/releases/tag/v0.18.0) · Apple Silicon Mac · macOS 15 及以上 · APFS 数据卷

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/engines-dark.png">
  <img src="docs/assets/readme/engines-light.png" width="1000" alt="引擎管理示例，日常应用正在运行，游戏分身可单独启动">
</picture>

[首次安装](#首次安装) · [多开与同步](#多开与同步) · [键位与录制](#键位与录制) · [自动化与开发](#自动化与开发) · [更新日志](https://github.com/hbdzh/miko-simulator/releases)

</div>

## 首次安装

**第一次用，想一次下载完？** 选 Android 15 离线版。已经有 Cuttlefish arm64 镜像，或准备稍后在线下载，选轻量版。两个版本的功能相同，都不需要安装 Android Studio。

1. **安装 miko。** 打开 DMG，把 `miko simulator.app` 拖到「应用程序」。当前版本使用 ad-hoc 签名。如果 macOS 阻止首次打开，请确认安装包来自[官方发布页](https://github.com/hbdzh/miko-simulator/releases/latest)，再到「系统设置 → 隐私与安全性」选择「仍要打开」。
2. **创建引擎。** 一台引擎就是一个独立的 Android 环境。离线版可直接安装内置镜像，轻量版可在线下载或从本地导入。选好镜像和硬件配置，点击「创建引擎」。
3. **打开第一个应用。** 在应用库点击「安装应用」并选择 APK 或 XAPK。安装后点击应用图标，miko 会按需启动引擎，直接打开应用窗口。

> 从 v0.13.1 或更早版本升级？旧版 AVD 和 Quick Boot 快照无法迁入新引擎。请先在应用内同步或导出重要数据，再按[升级说明](https://github.com/hbdzh/miko-simulator/releases/tag/v0.14.0)操作。

## 多开与同步

| 想做什么 | 如何操作 |
| --- | --- |
| 同时登录两个账号 | 在应用的「更多」菜单选择「新建分身」。分身使用独立引擎，首次打开时可能需要重新登录或下载资源。 |
| 让多台引擎执行相同操作 | 从独立应用窗口打开「同步器」，选定主控和跟随端，点击「开始同步」。只有一台引擎时，可直接新建或启动另一台。 |
| 只看主控画面 | 让跟随端在后台运行，需要查看时，在同步器里点击「显示窗口」。关闭同步器窗口后同步仍会继续，结束时请点「停止同步」。 |
| 控制多开的资源占用 | 在「引擎管理」中查看内存预算、调整后台画面策略，或批量启动和停止引擎。 |

同步器可转发触控、键盘、文本、手柄输入和脚本回放。跟随端默认锁定本地输入，避免误触。画面比例不同时，可在「同步选项」中将坐标适配设为「等比留黑」。[查看同步指南](docs/sync.md)

## 键位与录制

在独立窗口的「更多」菜单里，可以调节音量、开启屏幕翻译、调整画面锐化，或把窗口置顶。安装应用和发送文件有独立入口，传入安装包时也可以只复制文件。

- **[键位映射与手柄](docs/key-mapping.md)**　把键盘、鼠标或手柄操作映射到画面上的按钮和摇杆。为不同游戏保存方案，切换应用时自动切换键位。
- **[操作录制](docs/player-scripts.md)**　录下一次点击、滑动和文字输入，之后可以编辑步骤、调整等待时间，按次数或时长循环回放。
- **截图与录屏**　保存 PNG 截图或录制 MP4 视频。需要关闭播放器窗口时，可在工具箱使用无窗口后台录制，生成的视频不含声音。

<details>
<summary>查看键位、回放和外设选项</summary>

- 键位可设置单点、长按、连点、滑动、录制手势、方向摇杆、视角控制、技能瞄准和脚本触发。连点间隔可在 40–5000 毫秒之间调整。
- 手柄支持原生直通和触控映射，可按手柄及应用设置摇杆死区、灵敏度、轴向和扳机阈值。触控板支持双指捏合缩放。
- 操作脚本以 JSON 保存，可重排步骤、引用其他脚本片段，以 0.25×–4× 速度回放。播放器失焦时会停止回放并释放输入。
- 在设置中开启「共享 Mac 蓝牙 LE」，可将低功耗蓝牙外设连接到选中的运行中引擎。同一时间只有一台引擎能使用这项共享。

</details>

## 自动化与开发

**操作步骤固定**时，可以直接回放录制的脚本。**需要根据画面做判断**时，用[界面流程编辑器](docs/ui-workflows.md)等待某个按钮出现，再点击、分支或重试。可以从控件树选取元素，也可以截取画面作为匹配模板。

| 入口 | 用途 |
| --- | --- |
| [引擎工具箱](docs/device-center.md) | 模拟定位与路线、摄像头、麦克风和网络状况，查看 Logcat、资源占用与 Android 控件树。 |
| [Root 管理](docs/root.md) | 为不同引擎选择不启用 Root、Shell Root 或完整 Magisk Root。 |
| [MCP 智能体](docs/mcp.md) | 在「设置 → 智能体」配置 Codex 或 WorkBuddy，让智能体截图、读取控件树、点击和输入文字。 |
| [命令行](docs/cli.md) | 从终端管理引擎、安装应用、连接 ADB 或运行自动化流程。 |

<details>
<summary>从终端查看引擎列表</summary>

如果将 miko 安装在「应用程序」目录，可以直接使用应用包里的命令行工具。

```bash
"/Applications/miko simulator.app/Contents/Helpers/miko" device list
```

关闭播放器窗口后，仍可通过 CLI 和 MCP 操作运行中的引擎。更多命令和事件见[控制协议](docs/control-protocol.md)。

</details>

## 从源码编译

桌面界面使用 SwiftUI 和 AppKit，后台服务使用 Rust。每台引擎运行独立的 Avo 进程，通过 Apple Hypervisor.framework 虚拟化，使用 Metal 显示画面。引擎之间共享基础镜像，借助 APFS 写时复制隔离各自的数据。

请先按[贡献指南](CONTRIBUTING.md)及 [macOS 打包说明](packaging/macos/README.md)准备工具链、Avo 运行时和 Android 平台工具。

```bash
bash apps/miko-swiftui/build-center.sh   # 构建开发版
cargo xtask release --rehearsal         # 在隔离环境中演练打包和安装
```

[文档总览](docs/README.md) · [架构决策](docs/decisions/) · [反馈问题](https://github.com/hbdzh/miko-simulator/issues) · [报告安全问题](SECURITY.md)

## 开源与致谢

miko 模拟器基于 [Jidr](https://github.com/jidr-dev/jidr) 开发，现使用 [Avo](https://github.com/nizwar/avo) 的 VMM 和图形管线。感谢相关上游项目的贡献者。

- Swift/AppKit 桌面界面采用 [GPL-3.0-only](apps/miko-swiftui/LICENSE-GPL) 许可证。
- Rust 桥接、CLI、MCP 与后台服务采用 [Apache-2.0](LICENSE-APACHE) 许可证。
- 第三方组件与内置镜像的完整版权、许可证及对应源码说明见 [NOTICE](NOTICE) 与 [clean-room 文档](docs/clean-room.md)。

<details>
<summary>历史旧版（v0.10.0）运行时源码与许可证归档</summary>

- [定制核心源码、补丁与许可证](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-review-0.10.0.tar.gz)
- [AOSP 项目源码快照](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-projects-0.10.0.tar)
- [AOSP 依赖源码候选包](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-dependency-sources-0.10.0.tar.gz)
- [Magisk 许可证声明](packaging/magisk/NOTICE.txt)

</details>
