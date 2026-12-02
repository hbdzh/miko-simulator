# 项目脚本

脚本按用途保留在本目录；运行前请查看脚本开头的条件和参数。SwiftUI 专用脚本位于 [`apps/miko-swiftui/`](../apps/miko-swiftui/README.md)，发行流程入口见[打包材料索引](../packaging/README.md)。

- `e2e-cli.sh`：Apple Silicon 端到端验证，使用时需要准备相应测试环境。
- `audit-runtime-dependencies.py`：历史运行时依赖审核工具，旧核心的重建入口见版本化说明；限制和参数见[运行时源码记录](../packaging/runtime-source/README.md)。
