<div align="center">

<img src="assets/brand/app-icon-512.png" width="112" alt="miko 模拟器 图标">

# miko 模拟器

**面向 Apple Silicon Mac 的轻量开源 Android 模拟器与多开管理工具。**

基于 Apple `Hypervisor.framework`（Avo VMM）与 `Metal`（`gfxstream` + `MoltenVK`）构建原生桌面体验，支持应用库直达、应用分身多开、多设备同步与 AI 自动化控制。

<p>
  <a href="https://github.com/hbdzh/miko-simulator/releases"><img alt="Release" src="https://img.shields.io/github/v/release/hbdzh/miko-simulator?style=flat-square&color=9D4A3D"></a>
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-macOS%2015%2B-343A40?style=flat-square&logo=apple&logoColor=white">
  <img alt="SwiftUI" src="https://img.shields.io/badge/Desktop-SwiftUI-46556B?style=flat-square">
  <img alt="Rust" src="https://img.shields.io/badge/Core-Rust-46556B?style=flat-square&logo=rust&logoColor=white">
  <img alt="MCP" src="https://img.shields.io/badge/AI-MCP-46556B?style=flat-square">
</p>

[核心功能](#核心功能) · [多开与同步器](#多开与同步器) · [操作录制与键位映射](#操作录制与键位映射) · [自动化与 AI](#自动化与-ai) · [安装与使用](#安装与使用) · [文档](#文档)

</div>

## 核心功能

### 应用库直达与独立应用窗口

- **打开即用**：应用库自动聚合已安装 Android 应用，支持搜索、收藏、最近使用与拖入 APK/XAPK 安装，无需每次先进入完整 Android 桌面。
- **独立应用窗口**：每款应用可作为单独的 Mac 窗口启动与切换，拖拽边框即可实时同步调整 Android 渲染分辨率；配合「窗口模糊透明」与浅色/深色外观融入 macOS 桌面。
- **应用分身与实用小工具**：在应用详情内一键克隆生成隔离引擎分身；窗口内置 **Mac 剪贴板互通**、**中文与 Emoji 安全输入**（剪贴板中转后自动还原宿主内容）、**屏幕实时文字翻译**、**PNG 截图**与 **MP4 录屏**（支持无窗口后台静音录制）。

### 多开与同步器

- **APFS 秒级写时复制（`clonefile`）多开**：每台引擎运行独立的 `avo-vmm` 进程与 `adb` 端点，共享同一份 Cuttlefish arm64 系统镜像，隔离用户数据层，几乎不额外占用系统盘空间。
- **跨引擎输入同步器**（[同步文档](docs/sync.md)）：
  - 指定主控（Leader）与多台从端（Follower），实时广播**触控手势、键盘按键、文本输入、手柄操控**以及**操作录制脚本回放**。
  - 支持多开窗口**等比留黑/比例校准**，避免不同尺寸从端坐标偏移；支持设定 0–20 ms **随机操作延迟抖动**以及默认锁定从端本地防误触。
  - **后台无窗口跟随**：开启同步后从端默认在后台静音运行，降低多开 GPU 与屏幕开销；需要查看某台从端画面时，在同步面板点一下「显示窗口」即可随时拉起独立窗口。
- **多开资源管控**：支持全局总内存上限约束、空闲自动暂停、批量启停/安装，以及切换后台画面帧回读策略（「省资源 / 标准」）。

### 操作录制与键位映射

- **操作录制与脚本回放**（[脚本格式与指南](docs/player-scripts.md)）：
  - 在播放器内录制触控、键位映射动作、文本输入、粘贴和系统按键，保存为结构化可编辑的 JSON 脚本库。
  - 支持在可视化列表里增删、重排、调整每步等待时长或串联复用其他脚本片段。
  - 回放支持按次数、总时长或无限循环运行，支持循环间隔、**0.25×–4× 倍速**调整、随时暂停恢复，并在窗口失焦或停止时自动释放全部触点与按键。
- **游戏键位映射**（[键位与手柄指南](docs/key-mapping.md)）：
  - 支持单点触碰、按住/切换长按、高频连点（40–5000 ms 可调）、自定义起终点滑动、手势轨迹录制。
  - 提供面向游戏的**方向摇杆**、**射击视角**（鼠标捕获驱动准星与灵敏度调节）、**技能指向施法**（含右键/自定义取消施法区域）以及**一键触发已录制脚本**。
  - 支持触控板双指捏合缩放、按前后台应用自动切换方案，并在失焦或切换界面时自动抬起触点避免卡键。
- **原生手柄接入**：通过 macOS `GameController` 支持 Android `uinput` 原生直通（含震动反馈）与手柄转触控映射，可按手柄型号及应用单独保存摇杆死区、灵敏度、轴向反转与扳机阈值。

### Avo 引擎、外设与开发者工具

- **原生虚拟化与硬件接入**：基于 Apple `Hypervisor.framework`（Avo v1.1.1）与 `IOSurface` + `Metal`（`gfxstream` + `MoltenVK`）管线；内置 `rootcanal` 与 Mac CoreBluetooth 桥接，可在设置中将 Mac 低功耗蓝牙（BLE）外设独占桥接到运行中的引擎并查看挂载状态。
- **设备工具箱**（[设备中心文档](docs/device-center.md)）：
  - **Root 与系统管理**（[Root 指南](docs/root.md)）：按设备独立切换无 Root / Shell Root / 完整 Magisk Root（支持全局默认策略持久化）、安装 Magisk 模块、导入并验证系统级 CA 证书与修改设备属性。
  - **环境与传感器**：支持 GPS 选点与 GPX/KML 路线回放、前后摄像头自定义图片/视频或 Mac 实时摄像头、Mac 麦克风与音频文件注入、来电/短信与蜂窝信号、弱网丢包/慢 DNS 与 HTTP 代理模拟、指纹模拟以及共享目录双向同步。
  - **调试工具**：内置 Logcat 实时过滤查看、CPU/内存占用监控与 **Android 控件树检查器**（支持抓取层级并复制文本、`resource-id` 或归一化坐标）。
- **后台常驻与客户端更新**：关闭桌面窗口后引擎可继续在后台运行，由菜单栏快捷面板随时管理；「关于」页支持检查并直接下载新版 DMG。

## 自动化与 AI

- **自动化流程编辑器**（[流程文档](docs/ui-workflows.md)）：可视化编排点击、滑动、输入、等待、元素判断分支与有限重试，支持**直接从 Android 控件树检查器拾取控件 ID/坐标**或截取图像模板做匹配，支持多设备并行调试运行与查看每个节点的实时截图与错误。
- **MCP 智能体接入**（[MCP 指南](docs/mcp.md)）：原生提供 `miko mcp` stdio 服务，可在「设置 → 智能体」一键写入 Codex / WorkBuddy 配置，让 AI 读取控件树、截图并控制多台引擎。
- **命令行控制**：通过 `miko` CLI 脚本化完成引擎生命周期、ADB 转发、文件同步、输入同步与流程执行（[命令行文档](docs/cli.md)）。

## 安装与使用

运行环境要求：**Apple Silicon Mac、macOS 15 或更高版本、APFS 数据卷**。

从 [GitHub Releases](https://github.com/hbdzh/miko-simulator/releases) 下载对应版本的 DMG：

| 发行版本 | 文件名示例 | 适用场景 |
| --- | --- | --- |
| **标准轻量版** | `miko-simulator-0.16.0-arm64.dmg` | 体积轻巧，首次创建引擎时按需联网下载或本地导入 Cuttlefish arm64 镜像 |
| **内置镜像离线版** | `miko-simulator-0.16.0-android15-arm64.dmg` | 随包内置经校验的官方 AOSP Android 15 arm64 镜像（build `13455678`），可免下载离线安装 |

1. 打开下载的 `.dmg`，将 **miko simulator.app** 拖入「应用程序」目录。
2. 当前公开发行版使用 ad-hoc 签名；首次打开如遇 macOS 安全提示，请前往「系统设置 → 隐私与安全性」点击「仍要打开」。
3. 启动后按引导完成内置或在线 Android 15 镜像配置，即可创建引擎并安装运行 Android 应用。

> 应用包内已内置 `avo-vmm`、`gfxstream`、`MoltenVK` 与 `adb`，并提供 `miko` CLI、后台 `daemon` 与 `mcp` 服务，无需额外配置 Android Studio。默认数据目录位于 `~/Library/Application Support/miko/avo`。

## 从源码编译

```bash
bash apps/miko-swiftui/build-center.sh
cargo xtask release --rehearsal
```

构建完整发行版（含双版本 DMG 与环境要求）见 [贡献指南](CONTRIBUTING.md) 和 [macOS 打包说明](packaging/macos/README.md)。

## 文档

[文档总览](docs/README.md) · [设备中心](docs/device-center.md) · [多设备同步](docs/sync.md) · [操作录制](docs/player-scripts.md) · [键位映射](docs/key-mapping.md) · [Root 管理](docs/root.md) · [界面流程](docs/ui-workflows.md) · [MCP](docs/mcp.md) · [命令行](docs/cli.md) · [控制协议](docs/control-protocol.md) · [Clean-room 规则](docs/clean-room.md)

## 开源与致谢

miko 模拟器基于 [Jidr](https://github.com/AbdurahmanAlmehdi/jidr) 开发，现使用 [Avo](https://github.com/nizwar/avo) 的 VMM 和图形管线。感谢相关上游项目的贡献者。

- Swift/AppKit 桌面界面采用 [GPL-3.0-only](apps/miko-swiftui/LICENSE-GPL) 许可证。
- Rust 桥接、CLI、MCP 与后台服务采用 [Apache-2.0](LICENSE-APACHE) 许可证。
- 第三方组件与内置镜像的完整版权、许可证及对应源码说明见 [NOTICE](NOTICE) 与 [clean-room 文档](docs/clean-room.md)。

<details>
<summary>历史旧版（v0.10.0）运行时源码与许可证归档</summary>

- [定制核心源码、补丁与许可证](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-review-0.10.0.tar.gz)
- [AOSP 项目源码快照](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-projects-0.10.0.tar)
- [AOSP 依赖源码候选包](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-dependency-sources-0.10.0.tar.gz)
- 许可说明：[Magisk 许可证声明](packaging/magisk/NOTICE.txt)

</details>
