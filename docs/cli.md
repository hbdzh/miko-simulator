# miko 命令行

```bash
miko device create pixel --image-dir /path/to/cuttlefish
miko device start pixel
miko device list
miko device connect-info pixel
miko install pixel /path/to/app.apk
miko call media.screenshot '{"device":"pixel","path":"/tmp/pixel.png"}'
miko flow run workflow.json --device pixel --screenshots
miko device stop pixel
```

使用 App 内 `Contents/Helpers/miko` 时，新旧设备均优先使用该 App 内置的 VMM 和 adb。源码构建的独立 CLI 可通过 `--runtime-app`、`--adb-path` 或环境变量 `MIKO_AVO_RUNTIME_APP`、`MIKO_AVO_ADB` 指定本地运行时。设备名及文件路径由 daemon 保存，下次启动只需设备名。

`miko input-sync start 主控 跟随端` 启动同步，`miko input-sync stop` 结束。可用 `miko logcat`、`miko push`、`miko pull` 操作运行中的设备，`miko shell` 提供交互式命令与补全。机器可读输出加 `--json`。完整命令及字段见 [控制协议](control-protocol.md)。

通过 App 内置 CLI 执行 `miko record Phone ./clip.mp4 --seconds 10`，可为运行中的设备生成无声 MP4。播放器可以关闭。目标文件须为新文件，所在目录须已存在。用 `miko jobs list` 查看任务，`miko jobs cancel <job>` 可取消并丢弃未完成的录像。

通过 `miko call gps.route '{"device":"Phone","path":"/path/to/route.gpx"}'` 播放轨迹，在另一个终端调用 `gps.route_status`、`gps.route_control` 或 `gps.route_stop` 查看和控制进度。设备网络也可通过 `miko call network.set`、`network.shaping.set` 和 `network.proxy.set` 配置，参数见[控制协议](control-protocol.md)。

`miko daemon stop` 停止 daemon 和它管理的 Avo 进程。
