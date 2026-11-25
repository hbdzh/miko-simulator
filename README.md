<div align="center">

<img src="assets/brand/app-icon-512.png" width="112" alt="miko 模拟器 图标">

# miko 模拟器

**在 Mac 上运行和管理 Android 设备。**

miko simulator 是面向 Apple Silicon Mac 的开源 Android 模拟器管理工具。

<p>
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-macOS-343A40?style=flat-square&logo=apple&logoColor=white">
  <img alt="SwiftUI" src="https://img.shields.io/badge/Desktop-SwiftUI-46556B?style=flat-square">
  <img alt="Rust" src="https://img.shields.io/badge/Core-Rust-46556B?style=flat-square&logo=rust&logoColor=white">
  <img alt="MCP" src="https://img.shields.io/badge/AI-MCP-46556B?style=flat-square">
</p>

[功能介绍](#功能介绍) · [安装与使用](#安装与使用) · [AI 与自动化](#ai-与自动化) · [文档](#文档)

</div>

## 功能介绍

在设备中心导入 Cuttlefish arm64 镜像，按名称启动或停止 Android 设备。每台设备有独立的 Avo 进程、ADB 端点和可写磁盘。磁盘通过 APFS 写时复制创建，多台设备复用同一份原始镜像数据。

播放器通过 Metal 显示 Android 画面，支持键位映射、连点、手势和手柄。点击播放器的「同步」可把这台设备的输入转发给其他运行中的设备。关闭播放器后，设备仍可供 CLI、MCP 和界面流程使用。

可以用界面控件树或图像模板定位元素，回放已有操作脚本，调试并保存逐节点截图。应用和文件操作通过 ADB 完成。

## 安装与使用

需要 **Apple Silicon Mac、macOS 15 或更高版本、APFS 数据卷**。

1. 安装 Avo.app 和 Android platform-tools，并准备已解包的 Cuttlefish arm64 镜像。
2. 从 [GitHub Releases](https://github.com/hbdzh/miko-simulator/releases) 下载与你要使用的版本对应的 DMG。
3. 打开 miko 模拟器，选择「设备 → 新建设备…」，输入设备名及镜像位置。Avo.app 或 adb 安装在非默认位置时，可在导入过程中选择实际路径。

本地镜像由 Avo 运行时加载。miko 的发布包包含 macOS 应用、CLI、daemon 与 MCP，不包含 Avo.app、Android platform-tools 或系统镜像。设备配置和写层默认位于 `~/Library/Application Support/miko/avo`，旧版 AVD 数据保留在原位置。

## AI 与自动化

在「设置」中复制 MCP stdio 配置，或使用 [MCP 使用指南](docs/mcp.md) 配置客户端。CLI 命令见 [命令行指南](docs/cli.md)，可在播放器关闭后运行 [界面流程](docs/ui-workflows.md)。

## 从源码编译

```bash
bash apps/miko-swiftui/build-center.sh
cargo xtask release --rehearsal
```

开发环境和本地验证见 [贡献指南](CONTRIBUTING.md)。

## 文档

[文档总览](docs/README.md) · [设备中心](docs/device-center.md) · [命令行](docs/cli.md) · [MCP](docs/mcp.md) · [控制协议](docs/control-protocol.md) · [贡献指南](CONTRIBUTING.md)

## 开源与致谢

miko 模拟器基于 [Jidr](https://github.com/AbdurahmanAlmehdi/jidr) 开发，现使用 Avo 的 VMM 和图形管线。感谢两项目的贡献者。Swift/AppKit 界面采用 [GPL-3.0-only](apps/miko-swiftui/LICENSE-GPL)，Rust 桥、CLI 和后台采用 [Apache-2.0](LICENSE-APACHE)。第三方组件许可见 [NOTICE](NOTICE)。

旧版发行包的模拟器运行时源码、补丁和许可证材料如下。

- [定制核心源码、补丁与许可证](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-review-0.10.0.tar.gz)
- [AOSP 项目源码快照](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-source-projects-0.10.0.tar)
- [AOSP 依赖源码候选包](https://github.com/hbdzh/miko-simulator/releases/download/v0.10.0/miko-runtime-dependency-sources-0.10.0.tar.gz)

上述材料包含已整理的源码和许可证；部分上游二进制的完整对应源码仍在核实，详情见[运行时溯源记录](docs/runtime-provenance-local.md)。

旧版发行包内置的 Magisk v30.7 是独立的 GPL-3.0-or-later 组件，附带许可证和源码获取说明。[对应源码](https://github.com/topjohnwu/Magisk/tree/e8a58776f1d7bdf852072ad0baa6eceb9a1e4aac)需包含该版本固定的子模块。获取和构建说明见 [Magisk 许可证声明](packaging/magisk/NOTICE.txt)。发行期间需确保该版本源码及子模块持续可获取，如上游地址失效，应提供可用的镜像。
