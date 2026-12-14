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

## 流程库和多引擎操作

在桌面端打开「自动化 → 编辑器 → 文件操作 → 保存到流程库（MCP）」。保存到流程库会创建独立副本，原 JSON 文件和草稿仍归用户管理。桌面端和 MCP 使用相同的数据目录才能看到同一份库。仅存在于旧版桌面偏好中的方案、收藏、默认分身和手柄调校，建议先打开新版应用再用 MCP 写入。

| 快捷工具 | 用途 |
| --- | --- |
| `flow_list` | 获取流程库中的名称、节点数和流程 ID |
| `flow_run` | 按流程 ID 和设备名提交一台或多台设备的流程，立即返回各设备的任务 ID 或错误 |
| `flow_schedules` | 跨设备查询等待中的一次性预约 |
| `flow_control` | 用 `device`、`command` 和对应的 `run_id` 暂停、继续、单步、停止、改期或立即执行 |
| `flow_history`、`flow_report` | 按 `offset` 和 `limit` 分页，使用记录 ID 读取报告与失败截图路径 |
| `sync_preset_list`、`sync_preset_launch` | 查询和启动多开方案。仅在传入 `synchronize: true` 时启动输入同步 |
| `screenshots` | 传入 `devices`，返回每台设备在本机的 PNG 路径或错误。要直接查看图片可调用单台 `screenshot` |
| `app_diagnose` | 传入 `device` 和 `package` 检查应用兼容性 |

例如，先用 `command_run` 创建一个等待 1 秒的流程。

```json
{"command":"flow.save","params":{"flow":{"name":"等待一秒","nodes":[{"type":"wait","ms":1000}]}}}
```

然后将返回的 `id` 填入 `flow_run`，将设备名换成本机正在运行的设备。

```json
{"id":"<流程 ID>","devices":["left","right"],"failure_screenshot":true}
```

用 `jobs_list` 或 `command_run` 调用 `jobs.get` 查看任务。任务 ID、流程库 ID 和运行 ID 各有用途。预约时额外传 `start_at`（未来 24 小时内的 Unix 秒），从 `flow_schedules` 取得 `run_id`。改期时向 `flow_control` 传 `command: "reschedule"` 和新的 `start_at`。任务结束后，从 `flow_history` 取得报告 ID。新版本已开始运行的流程使用运行 ID 作为报告 ID。

## 通过 command_run 管理本机数据

用 `command_list` 的 `prefix` 参数查看具体字段。也可在 CLI 使用 `miko call` 调用同名命令。

- `flow.list/get/save/delete` 只管理流程库副本。保存时省略 `id` 新建，传入已有 ID 更新。流程里的本地模板和录制脚本仍须可用。
- `sync.preset.list/get/save/delete/launch` 管理多开方案。保存至少需要 `name`、`leader` 和非空 `followers`。可传 `options` 和 `app`（含 `package`、`name`）。已有同步会话时须先停止同步。默认只在主控打开指定应用。传入 `synchronize: true` 时，在所有成员上打开指定应用并核对前台包名，核对失败不会开始同步。已经启动的设备不会因后续失败自动关闭。
- `compatibility.list/get/save/delete` 管理本地评价。保存时给出应用名 `name`、包名 `package`、引擎名 `engine` 和 `rating`。0 表示未评估，1 表示运行正常，2 表示部分可用，3 表示无法运行。诊断不会自动写入评价。
- `gamepad.list/get/save/delete` 管理已保存的手柄调校。保存时传入 `controller`（名称和可选的 vendor、product、package）与 `tuning`。左右摇杆各有 deadzone、sensitivity、invertX、invertY，另有 triggerThreshold。读取和删除时直接传控制器标识字段。按包名配置优先，切换应用或重新连接手柄时生效。
- `app.instance.list` 按包名查询安装状态。关机时为 null，查询失败时还包括 error。`app.instance.create` 需要源设备 `device`、新设备名 `target` 和包名 `package`。会启动源设备和新设备，复制安装包与 OBB，不复制账号或私有数据。创建后安装失败会保留新设备。`app.instance.set` 可设 `favorite` 和默认设备 `device`，设置默认设备时须已启动且安装该应用，空字符串清除默认设备。`app.instance.preferences` 查询收藏和默认设备。`app.instance.launch` 在指定或默认引擎启动应用。

删除流程库副本、方案、兼容性记录或手柄调校属于全局删除。默认 MCP 会拒绝这些操作，设备的智能体归属不适用于全局记录。只有明确启用 `--allow-destructive` 的服务才能通过 MCP 执行这些删除。报告和截图保存在本机，可能含有个人信息。
