# miko MCP

用 `miko mcp` 通过 stdio 启动服务。也可使用发布包中的 `.mcpb` 文件，或复制 macOS 应用「设置」中的配置。应用包内的 CLI 位于 `Contents/Helpers/miko`。

```json
{
  "mcpServers": {
    "miko": {
      "command": "/Applications/miko simulator.app/Contents/Helpers/miko",
      "args": ["mcp"]
    }
  }
}
```

先用 `command_run` 调用 `device.list`，然后按设备名运行 `device.start`。运行中的设备支持 `screenshot`、`ui_dump`、`tap`、`swipe`、`press_key`、`type_text` 和 `logcat_tail`。截图为原始分辨率，点击和滑动使用同一坐标。关闭播放器后仍可调用这些工具。

`screenshot` 从 scanout 0 取帧。`ui_dump` 优先通过 Guest Helper 返回 JSON 控件树，必要时回退到 ADB XML。用控件的 `bounds` 点击或滑动时传入 `coords: "device"`。树的坐标对应 `screen` 中的 Android 逻辑尺寸。`type_text` 通过 Guest Helper 向当前文本框粘贴 Unicode 文本，最多 256 KiB。

`record_screen` 使用 App 内置编码器为运行中的设备录制无声 MP4，参数为 `device`、Mac 上的绝对输出路径 `path` 和可选 `seconds`（默认 10）。播放器可以关闭。长录制返回任务，可用 `jobs_list` 查看进度，`jobs_cancel` 取消。

`command_list` 列出设备、应用、文件和流程命令。同步器可通过 `sync_start`、`sync_stop`、`sync_status` 操作。影响用户数据的命令限智能体拥有的设备，或在用户以 `--allow-destructive` 启动 MCP 时允许。
