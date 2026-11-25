# macOS 打包

应用、DMG 和 MCPB 使用 `cargo xtask release` 打包。应用包含 SwiftUI 界面、设备中心桥、CLI、daemon 和 MCP。Avo.app、platform-tools 和 Cuttlefish 镜像由用户单独提供。目录结构见 [SwiftUI 打包说明](../swiftui/README.md)。

## 本地验证

在 Apple Silicon Mac 上运行：

```bash
cargo xtask release --dry-run --scan
cargo xtask release --rehearsal
```

`--dry-run` 生成本地检查包；`--rehearsal` 还会执行隔离安装、启动和卸载检查。两者使用 ad-hoc 签名，不发布或替换已安装的软件。`report.md` 记录演练结果和未验证项。

## 自动流程和正式发行

[手动打包检查](../../.github/workflows/release-check.yml)构建和扫描 ad-hoc 签名的测试包，产物留在运行器上。

正式发行工作流会先执行 `cargo xtask release --preflight` 检查宿主平台。历史运行时的审核材料见[运行时溯源记录](../../docs/runtime-provenance-local.md)和[源码记录](../runtime-source/README.md)。

`sign.sh` 和 `verify.sh` 是保留的签名工具；现有 SwiftUI 正式打包尚未为全部桥接程序接通 Developer ID 签名、公证和装订。不能将本地 ad-hoc 演练视为这些检查已通过。
