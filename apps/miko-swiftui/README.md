# miko macOS 界面

界面运行在 Apple Silicon 与 macOS 15+。开发构建使用 `bash apps/miko-swiftui/build-center.sh`，可通过 `MIKO_CENTER_OUT` 指定输出目录。发布演练使用 `cargo xtask release --rehearsal`。

从「设备 → 新建设备…」导入 Cuttlefish arm64 镜像。Avo.app 和 platform-tools 的 adb 可从常用位置找到，或在导入时选择。开发环境支持 `MIKO_AVO_RUNTIME_APP`、`MIKO_AVO_IMAGE`、`MIKO_AVO_ADB` 和隔离数据目录的 `MIKO_HOME`。再次启动已保存的设备只需在设备列表中点「启动」。

播放器标题栏的「键位」打开映射编辑器，「同步」将输入转发到其他运行中的 Avo 设备。关闭播放器后 Android 继续运行，点「停止」关闭 VM。界面状态流程仍可使用运行中的设备截图、定位控件和匹配模板。

原版 Avo 运行时的授权和来源见 [NOTICE](../../NOTICE)。Android 系统镜像由用户单独准备。
