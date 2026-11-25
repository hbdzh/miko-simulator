# miko 控制协议 0.2

GUI、CLI 和 MCP 共用 daemon 的 Unix socket，默认位于 `~/Library/Application Support/miko/daemon.sock`。设置 `MIKO_HOME` 时使用 `$MIKO_HOME/data/daemon.sock`。每条消息为一行 UTF-8 JSON，采用 JSON-RPC 2.0。启动后先调用 `hello`，参数包含客户端版本 `version` 和可选的 `client`。客户端会检查返回的协议版本。

设备名由 ASCII 字母、数字、连字符和下划线组成，并以小写保存。设备配置由 `device.create` 注册，`device.start` 与 `device.stop` 为异步任务。异步调用返回 `{job, pending: true}`，可通过 `jobs.get`、`jobs.wait`、`jobs.cancel` 查询或取消。通过 `events.subscribe` 可订阅 `device.changed`、`job.started` 和 `job.progress` 等事件。

`device.connect_info` 返回一次启动的 `boot_id`、`adb_path`、`adb_serial` 与可空的 `frame {generation, shm_name}`。播放器和 daemon 都读取 scanout 0 的共享内存。`avo.screenshot` 和 `media.screenshot` 导出当前显示方向的 PNG。启动后的前 20 秒内，只有尚无已发布帧时才回退到 ADB。

`avo.input` 接受 `touch {id, x, y, down}`、`key {code, down}`、`named_key {key, down}`、`text {text}`、`gamepad {buttons, axes}` 和 `release`。坐标范围 0…32767，手柄轴按 `lx, ly, rx, ry, lt, rt, hatx, haty` 排列。发送触点、按键或手柄事件时，应维持同一个 Unix socket 连接直到释放。断开连接会释放仍保持的输入。

`avo.ui_dump` 通常返回 `{format: "json", tree, screen}`，树节点包含 `text`、`resource-id`、`bounds` 和 `children`。Guest Helper 不可用时返回 `{format: "xml", xml, screen}`。`screen` 是控件坐标使用的当前方向逻辑尺寸 `{width, height}`。`avo.geometry` 返回物理帧尺寸和旋转方向 `{width, height, rotation}`。设置 `include_logical: true` 时额外返回当前方向的 `logical_screen`。

`clipboard.get` 和 `clipboard.set` 通过每次启动独立的 Guest Helper 长连接操作文本剪贴板，写入上限 256 KiB。`device.clipboard.ready` 和 `device.clipboard.changed` 事件只包含 `device` 和 `boot_id`。`avo.input` 的 `editing_shortcut {key, text?}` 负责播放器编辑组合；粘贴带有 `text` 时，daemon 在 guest 确认写入后发送 Control+V。

录制脚本由 `script.*` 命令管理。播放器经 `script.play` 启动任务，通过 `script.play_control` 在同一连接暂停、继续或停止。`device.script` 随播放进度附带 `boot_id`、`play_id`、脚本 `id`、循环数和当前动作索引。详细行为见[播放器操作录制](player-scripts.md)。

`device.details` 返回 `shared_dir`、`shared_guest_path` 和 `shared_mount`。首次启动前 Mac 目录为空，设备停止时挂载状态为空。运行时状态为 `waiting`（等待 Android 公共存储就绪）、`mounted` 或 `failed`。`file.install` 的 `apk` 路径接受 APK、XAPK、APKM 和 APKS，整合包安装成功时额外返回 `package`。

`avo.status`、`avo.list` 和启动任务的结果可返回 `audio_tap {epoch, shm_name}`。播放器按本次启动的环标识只读映射 virtio-snd 播放共享内存，为宿主侧录屏提供 Android 音轨。

`avo.resize` 按 `boot_id` 切换运行中的分辨率，返回 `{width,height,native}`。在支持物理热切换的镜像上，`native` 为 `true`，物理帧尺寸可通过 `avo.geometry` 读取。其他镜像可切换 Android 逻辑显示尺寸，`native` 为 `false`。

`gps.set` 通过 Avo 的 Cuttlefish GNSS 设备设置运行中 VM 的经纬度。`gps.get` 读取本次启动设置的覆盖值，`gps.reset` 停止发送覆盖坐标，Android 可继续使用缓存的定位。未设置覆盖值时经纬度为 `null`。

`camera.set` 为下次启动保存设备的摄像头配置。前后均为 `default` 时使用系统摄像头。自定义模式下为各摄像头选择 `image`、`video` 或 `none`，文件来源需要镜像包含外部 V4L2 Camera HAL。`camera.get` 返回 `back` 和 `front`，文件来源使用 `imagefile:` 或 `videofile:` 前缀。通过独立 CLI 启动时，可在 daemon 环境中设置 `MIKO_CAMERA_FEED_BIN` 指向 macOS 应用包内的 `Contents/MacOS/Miko`。

`device.create` 和 `device.edit` 接受 `sync_mac_environment`，`device.details` 返回该设置。默认关闭。启用后，Guest Helper 在每次启动首次连接时应用 Mac 的时区、首选语言和深色模式。

`device.create` 和 `device.edit` 接受 `root_enabled`，`device.details` 和 `device.list` 返回该设置。默认关闭，修改后在下次冷启动生效。首次启用时会为该设备生成独立的 `init_boot` 副本。

## 命令参考

<!-- commands:begin (generated from commands.list; MIKO_UPDATE_DOCS=1 cargo nextest run -p miko protocol_doc) -->

### `app.*`

#### `app.inspect`

Package name of an APK on this machine

| Param | Type | Required | Description |
|---|---|---|---|
| `apk` | string | yes | Path of the APK on this machine. |

#### `app.launch`

Launch an installed app by package (or APK)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `package` | string |  | Package to launch, e.g. `com.example.shop`. |
| `apk` | string |  | Or an APK on this machine whose package to launch. |

#### `app.list`

List launchable third-party apps and their icons

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `app.uninstall`

Uninstall an app and its data · locks the device · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `package` | string | yes | Package name, e.g. `com.example.shop`. |

### `avo.*`

#### `avo.clipboard_sync`

Sync Mac clipboard text to running Avo devices

| Param | Type | Required | Description |
|---|---|---|---|
| `text` | string | yes |  |
| `only_boot_id` | uuid |  |  |
| `except_boot_id` | uuid |  |  |

#### `avo.geometry`

Read the Android display size and rotation

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `include_logical` | boolean |  | Include the oriented Android display size as logical_screen. |

#### `avo.input`

Inject normalized Avo touch, keyboard or gamepad input

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `event` | InputEvent | yes |  |

#### `avo.list`

List running Avo devices

No params.

#### `avo.record_control`

Pause, resume or cancel the player recording

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `command` | `pause` \| `resume` \| `cancel` | yes |  |

#### `avo.record_start`

Start recording player input

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `width` | integer | yes |  |
| `height` | integer | yes |  |

#### `avo.record_stop`

Save the current player recording

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `name` | string | yes |  |

#### `avo.resize`

Change a running Android display resolution

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `width` | integer | yes |  |
| `height` | integer | yes |  |

#### `avo.rotate`

Switch between portrait and landscape

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `direction` | integer |  | Direction: clockwise (1, the default) or counterclockwise (-1). |

#### `avo.screenshot`

Capture the current Android display as PNG without a window

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |

#### `avo.scripts`

List operation recordings available to Avo mappings

No params.

#### `avo.start`

Start a named Avo device from a local runtime · long-running (job) · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string |  | Device name, consisting of letters, numbers, hyphens or underscores. |
| `runtime_app` | string |  |  |
| `image_dir` | string |  |  |
| `adb_path` | string |  |  |

#### `avo.status`

Read a named Avo device's connection and display layout

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string |  |  |

#### `avo.stop`

Stop an Avo device

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |

#### `avo.sync`

Start or stop the Avo input synchronizer

| Param | Type | Required | Description |
|---|---|---|---|
| `leader` | uuid |  | The source VM's boot ID. Omit to end synchronization. |
| `followers` | uuid[] |  |  |

#### `avo.sync_status`

Read the Avo input synchronizer state

No params.

#### `avo.touch`

Update or release one Avo touch

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `point` | Point |  |  |

#### `avo.ui_dump`

Read the focused Android accessibility tree

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |

### `camera.*`

#### `camera.get`

Read the device camera sources

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `camera.set`

Save camera sources for the next device start

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `back` | `default` \| `none` \| `image` \| `video` | yes |  |
| `front` | `default` \| `none` \| `image` \| `video` | yes |  |
| `back_file` | string |  |  |
| `front_file` | string |  |  |

### `clipboard.*`

#### `clipboard.get`

Read the running Android clipboard

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `clipboard.set`

Write text to the running Android clipboard

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `text` | string | yes |  |

### `device.*`

#### `device.clone`

Clone a stopped Avo device and its persistent disks · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `name` | string | yes |  |
| `display_name` | string |  |  |

#### `device.connect_info`

Read the running Avo device connection

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.create`

Register a Cuttlefish arm64 device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name, consisting of ASCII letters, numbers, hyphens or underscores. |
| `display_name` | string |  | Name shown in the desktop device library. |
| `image_dir` | string | yes | Directory containing an unpacked Cuttlefish arm64 image. |
| `runtime_app` | string |  | Avo.app, when installed outside the Applications directories. |
| `adb_path` | string |  | The platform-tools adb executable. |
| `agent_owned` | boolean |  |  |
| `hardware` | Hardware |  | Initial VM hardware and Android product profile. |
| `sync_mac_environment` | boolean |  |  |
| `root_enabled` | boolean |  | Enable Magisk Root at the first boot. Defaults to false. |

#### `device.delete`

Delete a stopped Avo device and its data · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.details`

Read a saved Avo device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.edit`

Rename or edit a stopped Avo device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `name` | string |  |  |
| `cpus` | integer |  |  |
| `ram_mb` | integer |  |  |
| `width` | integer |  |  |
| `height` | integer |  |  |
| `density` | integer |  |  |
| `sync_mac_environment` | boolean |  |  |
| `root_enabled` | boolean |  | Enable Magisk Root at the next cold boot. |

#### `device.list`

List saved Avo devices and their running state

No params.

#### `device.start`

Start a saved Avo device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.stop`

Stop an Avo device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

### `file.*`

#### `file.install`

Install an APK, XAPK, APKM or APKS on Android · long-running (job) · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `apk` | string | yes | Path to an APK, XAPK, APKM or APKS file on the Mac. |
| `replace` | boolean |  |  |
| `grant_permissions` | boolean |  |  |
| `downgrade` | boolean |  |  |

#### `file.pull`

Copy a file from the Android device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `local` | string | yes |  |
| `remote` | string |  |  |

#### `file.push`

Copy a local file to the Android device · long-running (job) · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `local` | string | yes |  |
| `remote` | string |  |  |

### `flow.*`

#### `flow.control`

Pause, resume, step or stop a workflow

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `command` | string | yes |  |

#### `flow.run`

Run a conditional workflow on one device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `flow` | Flow | yes |  |
| `start_paused` | boolean |  |  |
| `screenshots` | boolean |  |  |

#### `flow.status`

Get the device workflow state

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |

#### `flow.validate`

Validate a conditional workflow

| Param | Type | Required | Description |
|---|---|---|---|
| `flow` | Flow | yes |  |

### `gps.*`

#### `gps.get`

Read the Avo GNSS location override

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `gps.reset`

Clear the Avo GNSS location override

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `gps.set`

Set the Avo GNSS location

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `latitude` | number | yes |  |
| `longitude` | number | yes |  |

### `image.*`

#### `image.add`

Register an unpacked local image

| Param | Type | Required | Description |
|---|---|---|---|
| `image_dir` | string | yes | Directory containing an unpacked Cuttlefish arm64 image. |

#### `image.list`

List local Cuttlefish images

No params.

### `jobs.*`

#### `jobs.cancel`

Cancel a running job

| Param | Type | Required | Description |
|---|---|---|---|
| `job` | uuid | yes | Job id. |

#### `jobs.get`

A job's state, progress and result

| Param | Type | Required | Description |
|---|---|---|---|
| `job` | uuid | yes | Job id. |

#### `jobs.list`

Running jobs (and finished ones with all=true)

| Param | Type | Required | Description |
|---|---|---|---|
| `all` | boolean |  | Include finished jobs. |

#### `jobs.wait`

Wait for a job to finish and return it

| Param | Type | Required | Description |
|---|---|---|---|
| `job` | uuid | yes |  |
| `timeout_s` | integer |  | Give up after this many seconds and return the job as it is. |

### `logcat.*`

#### `logcat.clear`

Clear the Android log · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `logcat.dump`

Read the Android log

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `lines` | integer |  |  |
| `filter` | string[] |  |  |

### `media.*`

#### `media.screenshot`

Save the current Android display as a PNG

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes |  |

### `script.*`

#### `script.actions`

Read the actions and revision of an operation recording

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `script.delete`

Delete an operation recording · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `script.edit`

Edit the actions of an operation recording

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |
| `revision` | string | yes |  |
| `edit` | ActionEdit | yes |  |

#### `script.export`

Export an operation recording to a local file · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |
| `path` | string | yes |  |

#### `script.import`

Import an operation recording from a local file

| Param | Type | Required | Description |
|---|---|---|---|
| `path` | string | yes |  |

#### `script.list`

List saved operation recordings

No params.

#### `script.play`

Play an operation recording on a running device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `play_id` | uuid | yes | Unique identifier supplied by the player for this run. |
| `id` | uuid | yes |  |
| `options` | PlaybackOptions |  | Overrides the script's stored defaults for this run. |

#### `script.play_control`

Pause, resume or stop playback on the player connection

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `play_id` | uuid | yes |  |
| `command` | `pause` \| `resume` \| `stop` | yes |  |

#### `script.rename`

Rename an operation recording

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |
| `name` | string | yes |  |
<!-- commands:end -->

## 变更记录

- 0.2 增加按设备保存的 `root_enabled`，支持创建和停机编辑时设置 Magisk Root。

- 0.2 增加停机设备编辑和删除、Guest Helper 剪贴板及控件树、共享内存截图与播放器编辑快捷键。控件树保留 XML 兜底。

- 0.2 为设备创建和停机克隆添加可选显示名称，设备详情提供可用的 ADB 序列号，旋转支持指定方向。

- 0.2 扩展设备硬件配置，增加本地镜像目录、停机克隆、屏幕旋转和操作录制命令。播放器状态返回 Android 显示方向。
- 0.2 修复启动期间关闭 daemon 和 ADB 断线恢复。`avo.input` 的 `text` 支持 UTF-8，必要时经 Android 剪贴板输入。
- 0.2 切换到 Avo 设备注册和运行时连接。移除旧版 AVD、gRPC、快照、休眠、设备池与 Root 命令。现有设备需要用 Cuttlefish 镜像重新创建。
- 0.1 增加 Avo 开发版的共享内存显示、输入和同步命令，以及无窗口截图。
