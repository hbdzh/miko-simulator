# 参与 miko 模拟器开发

欢迎提交问题、修复、功能和文档。本指南说明环境、项目约定和 PR 流程；项目文档入口见[文档总览](docs/README.md)。

## 开始之前

- **报告问题**：请提供 macOS 版本、Mac 型号、Cuttlefish 镜像构建号、操作步骤和实际结果。`miko --json …` 输出与后台日志有助于排查。
- **提出功能**：先查看 [GitHub Issues](https://github.com/hbdzh/miko-simulator/issues)；较大的变更建议先讨论方案。
- **报告安全问题**：不要创建公开 Issue，请按照[安全策略](SECURITY.md)私下报告。

## 准备环境

使用 Apple Silicon、macOS 15+、Xcode 及仓库固定的 Rust 工具链。构建桌面应用或发行包前，运行 `rustup target add aarch64-unknown-linux-musl`，用于编译设备内的 Android ID 工具。以 `cargo xtask ci` 运行 Rust 检查，用 `bash apps/miko-swiftui/test.sh` 运行 Swift 逻辑与本地化检查。

如已备好原版 Avo.app、platform-tools 和已解包的 Cuttlefish arm64 镜像，可设置 `MIKO_AVO_RUNTIME_APP`、`MIKO_AVO_ADB` 和 `MIKO_AVO_IMAGE`，再运行 `cargo xtask e2e-mac`。测试在独立的临时目录中准备 APFS 写层。

## 项目结构与约定

项目由 `crates/` 中的核心、后台和客户端、`apps/miko` 命令行及 `apps/miko-swiftui` 原生界面组成；[架构决策](docs/decisions/)记录产品和技术决定。若改动与已有决策冲突，请先提出讨论。

- **避免崩溃**：测试之外禁止 `unwrap`、`expect`、`panic!`、`todo!`、`unimplemented!` 和 `dbg!`；返回 `miko_core::MikoError`。
- **默认禁止 `unsafe`**：确有必要时仅在相关 crate 局部允许，并解释原因。
- **验证修复**：保留已有回归测试，按变更风险选择必要的验证。
- **许可证分离**：`apps/miko-swiftui` 的 Swift/AppKit 代码使用 GPL-3.0-only；Rust 桥、CLI、后台及其他 Apache crate 使用 Apache-2.0，不得依赖 Slint 或 GPL GUI crate。`cargo xtask license-check` 检查此边界。
- **Clean room**：使用 Genymotion 公开文档、公开 AOSP 模拟器 proto 和公开 SDK 工具的可观察行为；不得反编译或检查 Genymotion 二进制文件，不得复制 Magisk、rootAVD 的 GPL 代码，也不得打包系统镜像。固定校验值的官方 Magisk APK 可作为独立组件随许可证及源码获取说明一起提供；模拟器工具须完成相应审核。详见 [clean-room 规则](docs/clean-room.md)。
- **协议变更**：修改线协议、现有命令参数或结果、错误码或事件时，更新[控制协议](docs/control-protocol.md)的变更记录。用 `MIKO_UPDATE_DOCS=1 cargo nextest run -p miko protocol_doc` 更新命令参考。
- **保留用户设备数据**：模拟器验收在独立目录启动 Avo 设备，使用已解包镜像生成隔离的磁盘数据。
- **保持仓库精简**：本地协作指令、个人工具和临时产物留在本机；提交时只包含产品、用户文档、构建测试或许可证履约所需文件。

## 提交 PR

1. 从仓库默认分支创建工作分支，保持改动聚焦。
2. 使用[约定式提交](https://www.conventionalcommits.org/)，如 `feat(widgets): …`、`fix(root): …`、`docs: …`、`test: …` 或 `ci: …`；类型影响版本和变更日志。
3. 运行 `cargo xtask ci`；若改动涉及模拟器测试且具备镜像，也运行相关测试。
4. 更新受影响的文档，向默认分支提交 PR，并说明实际验证结果。
5. CI 在 Apple Silicon 上运行 Rust 格式、严格 Clippy、nextest 和许可证检查。代码改动还会运行 Swift 开发与优化构建、逻辑测试、本地化和设计令牌检查。合并前需要维护者审查。

共享 CI 的模拟器测试可能较慢；如果与本次改动无关的测试失败，请在 PR 中说明，维护者可重新运行。

## 发行

macOS 应用内置 Avo VMM、图形库和 adb，系统镜像由用户单独提供。本地构建输入、演练和签名状态见 [macOS 打包](packaging/macos/README.md)及 [SwiftUI 打包](packaging/swiftui/README.md)。

## 贡献的许可证

提交贡献即表示同意使用所修改文件对应的许可证：通常为 Apache-2.0；`apps/miko-swiftui` 的 Swift/AppKit 代码为 GPL-3.0-only，Rust 桥为 Apache-2.0。
