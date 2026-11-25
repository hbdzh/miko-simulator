# miko 打包

使用 `cargo xtask release --rehearsal` 在 Apple Silicon Mac 上生成本地 DMG 和 MCPB。演练会挂载 DMG、检查包内二进制与签名，并在隔离的数据目录启动应用和 daemon。产物默认位于 `target/release-rehearsal`。

macOS 应用内置 avo-vmm、gfxstream、MoltenVK 和 adb。单独的 MCPB 提供 MCP 服务，可配合已运行的 miko daemon 使用。Android 系统镜像由用户单独提供。使用 `--scan` 检查系统镜像、额外的 SDK 文件和 APK。历史版本的运行时许可证及源码记录见 `runtime-source/` 和 `magisk/`。
