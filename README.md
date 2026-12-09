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

[功能亮点](#功能亮点) · [安装与使用](#安装与使用) · [AI 与自动化](#ai-与自动化) · [从源码编译](#从源码编译) · [文档](#文档)

</div>

## 功能亮点

- **应用库直达与独立应用窗口**：打开即见已安装应用，可直接搜索、收藏、拖入 APK 安装或启动独立 Mac 应用窗口；拖拽窗口可自动适配分辨率，支持应用分身数据隔离、中文/Emoji 剪切板安全输入与屏幕实时翻译。
- **Avo 引擎与低功耗蓝牙桥接**：基于 `avo-vmm`（Avo v1.1.1）与 APFS 写时复制（`clonefile`）多开克隆，共享同一份 Cuttlefish arm64 镜像；内置 `rootcanal` 与 Mac CoreBluetooth BLE 桥接，支持按需将低功耗蓝牙外设独占桥接到当前引擎。
- **Metal 渲染与完整外设操控**：共享内存经 `IOSurface` + `Metal` 渲染，支持后台降载拷贝；内置键位映射（支持防抖与触控板双指捏合缩放）、连点宏、手势录制、原生手柄接入以及跨引擎多开输入同步器（从端默认后台同步，可一键唤出窗口）。
- **引擎管理、调试与工具箱**：统一管理默认 Root 模式（无 / Shell Root / Magisk）与 CPU/内存/分辨率策略；提供系统状态监控、前后摄像头图片/视频输入、GPS 路线与网络模拟、共享目录同步、无窗口后台静音录屏及 Android 控件树检查器。
- **原生桌面外观与后台常驻**：支持浅色、深色与「窗口模糊透明」毛玻璃外观，配备菜单栏快捷面板；关闭应用窗口后引擎仍可在后台持续运行，供 CLI、MCP 与自动化流程调用，支持设置页内下载更新 DMG。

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

## AI 与自动化

- **自动化流程编辑器**：内置可视化的界面状态流程编辑器，支持界面控件树（UI Tree）与图像模板定位、逐节点截图调试以及无窗口后台运行（[界面流程指南](docs/ui-workflows.md)）。
- **MCP 智能体接入**：在「设置 → 智能体」中一键复制或配置 Codex / WorkBuddy 等客户端的 MCP stdio 接入参数（[MCP 使用指南](docs/mcp.md)）。
- **命令行工具**：通过 `miko` CLI 管理引擎、传输文件、执行输入与自动化任务（[命令行指南](docs/cli.md)）。

## 从源码编译

```bash
bash apps/miko-swiftui/build-center.sh
cargo xtask release --rehearsal
```

构建完整发行版（含双版本 DMG 与环境要求）见 [贡献指南](CONTRIBUTING.md) 和 [macOS 打包说明](packaging/macos/README.md)。

## 文档

[文档总览](docs/README.md) · [设备中心](docs/device-center.md) · [命令行](docs/cli.md) · [MCP](docs/mcp.md) · [多设备同步](docs/sync.md) · [控制协议](docs/control-protocol.md) · [Clean-room 规则](docs/clean-room.md)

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
