# SwiftUI 打包

`cargo xtask release` 是应用的唯一打包实现：构建 `miko simulator.app`、arm64 DMG、MCP 包和 `SHA256SUMS`，默认输出到 `target/release-artifacts`。应用元数据模板为 `Miko-Info.plist.in`，bundle 标识为 `ly.miko.Miko`。工作区版本用于 CLI、应用 plist 和资源文件名；模板中的 `@VERSION@` 刻意保留为占位符。

## 本地演练

在 Apple Silicon Mac 上运行：

```bash
cargo xtask release --dry-run --scan
cargo xtask release --rehearsal
```

应用包在 `Contents/Helpers/` 内置 avo-vmm、gfxstream、MoltenVK 和 adb。Cuttlefish arm64 系统镜像由用户单独提供。`--scan` 检查包内是否误带额外的 SDK 文件、系统镜像或 APK。

`--rehearsal` 使用 ad-hoc 签名，在临时目录验证 DMG、MCPB、安装、启动和卸载，生成 `target/release-rehearsal/report.md`。`apps/miko-swiftui/package-test.sh` 调用同一流程。

## 自动流程与发行限制

普通 CI 验证优化构建和 macOS 部署版本。手动打包检查运行 `cargo xtask release --dry-run --scan`。正式发行的再发行审核、Developer ID 签名和公证见 [macOS 打包说明](../macos/README.md)。

## 应用结构

```text
miko simulator.app/Contents/
  Info.plist, PkgInfo
  MacOS/Miko                     SwiftUI/AppKit 设备中心和播放器窗口（GPL）
  Helpers/miko                   CLI / daemon / MCP（Apache）
  Helpers/miko-center-bridge     设备中心 JSON-RPC 桥（Apache）
  Resources/Miko.icns
  Resources/en.lproj, zh-Hans.lproj
  Resources/device-list.png, device-detail.png, device-stopped.png
  Resources/fonts/               TTF 与 OFL 声明
  Resources/licenses/            LICENSE-APACHE、LICENSE-GPL、NOTICE
```

正常启动时，主程序从应用包内寻找 helper，并使用标准 miko 数据目录。显式传入 `CENTER_BRIDGE` 做开发验证时，需设置隔离的 `MIKO_HOME`。
