# macOS 打包

应用、DMG 和 MCPB 使用 `cargo xtask release` 打包。应用包含 SwiftUI 界面、设备中心桥、CLI、daemon、MCP、avo-vmm、gfxstream、Vulkan Loader、MoltenVK 和 adb。Cuttlefish 镜像由用户单独提供。目录结构见 [SwiftUI 打包说明](../swiftui/README.md)。

## 本地验证

在 Apple Silicon Mac 上准备以下构建输入。自动打包使用 [Avo v1.1.0](https://github.com/nizwar/avo/releases/tag/v1.1.0) 的固定源码版本、同一发行版的图形库和 [Android SDK Platform-Tools 37.0.0](https://developer.android.com/tools/releases/platform-tools)。

- `MIKO_AVO_SOURCE` 指向 Avo 源码目录，默认使用 miko 的同级目录 `avo`。打包时从该目录的 `engine/hvf` 编译 `avo-vmm`。
- `MIKO_GFXSTREAM_DIR` 指向 Avo 的图形库目录，默认使用该源码目录的 `build/gfxstream`。可用 Avo 的 `scripts/build-gfxstream.sh` 准备，也可提取同版本发行包的 `Contents/Resources/gfxstream` 作为构建输入。
- `MIKO_PLATFORM_TOOLS_DIR` 指向 macOS platform-tools 目录，需有 `adb` 和 `NOTICE.txt`。默认查找 `$ANDROID_HOME/platform-tools` 和 `$ANDROID_SDK_ROOT/platform-tools`。

```bash
cargo xtask release --dry-run --scan
cargo xtask release --rehearsal
```

`--dry-run` 生成本地检查包；`--rehearsal` 还会执行隔离安装、启动和卸载检查。两者使用 ad-hoc 签名，不发布或替换已安装的软件。`report.md` 记录演练结果和未验证项。

## 自动流程和正式发行

[手动打包检查](../../.github/workflows/release-check.yml)构建和扫描 ad-hoc 签名的测试包，产物留在运行器上。

正式发行工作流通过 `cargo xtask release --preflight` 检查内置运行时的再发行审核状态。现阶段验证本地演练包。历史运行时的审核材料见[运行时溯源记录](../../docs/runtime-provenance-local.md)和[源码记录](../runtime-source/README.md)。

`sign.sh` 先签图形库和辅助程序，再签整个应用。`avo-vmm` 由 miko 签入 Hypervisor entitlement。Developer ID 签名、公证和装订仍需单独验证。

### 0.14.0 的 Avo 输入

使用 Avo 提交 `23fbb0d22dec815c84d704d91c76b6a4406d7bbc` 并在其根目录应用 [输出静音补丁](../avo/output-mute.patch)。将 `MIKO_AVO_SOURCE` 指向该源码树。图形库与 ADB 的归档和校验值见 [CI 输入步骤](../../.github/actions/prepare-avo-runtime/action.yml)。本次内置运行时发行已获维护者确认。
