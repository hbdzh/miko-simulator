# miko 控制协议 0.3

GUI、CLI 和 MCP 共用 daemon 的 Unix socket，默认位于 `~/Library/Application Support/miko/daemon.sock`。设置 `MIKO_HOME` 时使用 `$MIKO_HOME/data/daemon.sock`。每条消息为一行 UTF-8 JSON，采用 JSON-RPC 2.0。启动后先调用 `hello`，参数包含客户端版本 `version` 和可选的 `client`。客户端会检查返回的协议版本。

设备名由 ASCII 字母、数字、连字符和下划线组成，并以小写保存。设备配置由 `device.create` 注册，`device.start`、`device.restart` 与 `device.stop` 为异步任务。异步调用返回 `{job, pending: true}`，可通过 `jobs.get`、`jobs.wait`、`jobs.cancel` 查询或取消。通过 `events.subscribe` 可订阅 `device.changed`、`job.started` 和 `job.progress` 等事件。

`device.reset` 仅允许在设备停止时重建该设备的磁盘；设备配置与 Mac 共享文件夹保留，Android 应用和数据会删除。设备或磁盘仍被其他 VMM 占用时会拒绝重置。

`app.copy_install` 接收源实例 `device`、目标实例 `target` 和应用包名 `package`，从运行中的源实例提取已安装的 APK、拆分包及该应用目录下的 OBB 扩展文件，安装到运行中的目标实例。账号和运行时产生的应用数据由目标实例独立管理。两个实例必须不同。

`file.sync.start` 支持 Mac 到 Android 单向同步或双向同步；`file.sync.list`、`file.sync.stop` 和 `file.sync.resolve` 查看、停止或处理冲突。可通过 `auto_resume` 保存同步基线并在设备启动后恢复（协议默认关闭，界面默认启用）。双向同步传播删除，双方分别修改同一文件或删除与修改冲突时等待手动处理。恢复前会检查 Mac 目录、设备数据盘和 Android 目录中的隐藏标记；身份变化、标记丢失或同步中断时暂停恢复，需先检查两端文件。停止同步会移除恢复记录，不删除两端文件。冲突详情在 `file.sync.list` 与 `file.sync.conflict` 中返回两侧文件大小（`local_size`、`remote_size`，字节），并保留修改时间（Unix 秒）和存在状态。相应文件不存在时，大小为 `null`。

`device.connect_info` 返回一次启动的 `boot_id`、`adb_path`、`adb_serial` 与可空的 `frame {generation, shm_name}`。播放器和 daemon 都读取 scanout 0 的共享内存。`avo.screenshot` 和 `media.screenshot` 导出当前显示方向的 PNG。启动后的前 20 秒内，只有尚无已发布帧时才回退到 ADB。

`avo.input` 接受 `touch {id, x, y, down}`、`key {code, down}`、`named_key {key, down}`、`text {text}`、`gamepad {buttons, axes}` 和 `release`。坐标范围 0…32767，手柄轴按 `lx, ly, rx, ry, lt, rt, hatx, haty` 排列。发送触点、按键或手柄事件时，应维持同一个 Unix socket 连接直到释放。断开连接会释放仍保持的输入。

`avo.ui_dump` 通常返回 `{format: "json", tree, screen}`，树节点包含 `text`、`resource-id`、`bounds` 和 `children`。Guest Helper 不可用时返回 `{format: "xml", xml, screen}`。`screen` 是控件坐标使用的当前方向逻辑尺寸 `{width, height}`。`avo.geometry` 返回物理帧尺寸和旋转方向 `{width, height, rotation}`。设置 `include_logical: true` 时额外返回当前方向的 `logical_screen`。

`avo.rotate` 优先使用 Android 的用户旋转设置；如果主屏的固定方向请求阻止旋转，则启用主屏的固定用户旋转策略。该策略可跨设备重启保留，并可能使主屏固定方向应用显示为带空白的兼容布局；独立应用的次级显示不受该主屏策略影响。

`clipboard.get` 和 `clipboard.set` 通过每次启动独立的 Guest Helper 长连接操作文本剪贴板，写入上限 256 KiB。`device.clipboard.ready` 和 `device.clipboard.changed` 事件只包含 `device` 和 `boot_id`。`avo.input` 的 `editing_shortcut {key, text?}` 负责播放器编辑组合；粘贴带有 `text` 时，daemon 在 guest 确认写入后发送 Control+V。

Android 应用安装、移除或变更时，`device.apps.changed` 事件包含 `device`、`boot_id` 和空的 `payload`；客户端可调用 `app.list` 更新应用目录。每个应用的 `banner` 为可选的本地横幅图片路径，应用未提供横幅或旧版助手未返回素材时可为空。

设备列表的 `paused` 表示同一运行代因空闲而暂停，并不表示设备已停止。`auto_pause.get` 返回空闲暂停间隔（分钟），`auto_pause.set` 可设为 0、1、5、15 或 30；0 为关闭。活动窗口、同步、后台任务、音视频和 ADB 操作会阻止暂停，使用设备时自动恢复；暂停期间 Android 的后台工作和通知不运行。

录制脚本由 `script.*` 命令管理。播放器经 `script.play` 启动任务，通过 `script.play_control` 在同一连接暂停、继续或停止。`device.script` 随播放进度附带 `boot_id`、`play_id`、脚本 `id`、循环数和当前动作索引。详细行为见[播放器操作录制](player-scripts.md)。

`device.details` 返回 `shared_dir`、`shared_guest_path` 和 `shared_mount`。首次启动前 Mac 目录为空，设备停止时挂载状态为空。运行时状态为 `waiting`（等待 Android 公共存储就绪）、`mounted` 或 `failed`。`file.install` 的 `apk` 路径接受 APK、XAPK、APKM 和 APKS，整合包安装成功时额外返回 `package`。

`device.create` 的 `hardware.data_mib` 可指定新设备的数据盘容量（2048–262144 MiB）。数据盘在首次启动时创建，Android 自行格式化；已创建的数据盘不会因配置变化而缩放。省略时保留镜像默认数据盘的原有行为。

`device.create` 的 `hardware.audio_enabled` 和 `device.edit` 的 `audio_enabled` 控制启动时的应用媒体声音，默认开启，修改在下次启动生效。关闭时静音 Android 媒体流，可在设备运行时调整音量；系统提示音和麦克风单独控制。该设置依赖镜像提供可用的 root shell 和 Android 音频服务。

`network.set` 在切换 Wi-Fi 或移动数据后短暂等待 Android 更新状态，并返回实际读取到的连接开关状态；若设备仍在切换，结果可能与请求不同，可再次调用 `network.get`。

`phone.sms` 遇到测试 SIM 尚未完成短信订阅注册时会短暂重试；成功表示已提交给 Android，实际接收仍取决于设备的短信服务。

`phone.gsm` 启用测试 SIM 并设置信号强度，不改变移动数据开关；两者的状态分别保存，并在设备启动时恢复。

`avo.status`、`avo.list` 和启动任务的结果可返回 `audio_tap {epoch, shm_name}`。播放器按本次启动的环标识只读映射 virtio-snd 播放共享内存，为宿主侧录屏提供 Android 音轨。

`avo.resize` 按 `boot_id` 切换运行中的分辨率，返回 `{width,height,native}`。在支持物理热切换的镜像上，`native` 为 `true`，物理帧尺寸可通过 `avo.geometry` 读取。其他镜像可切换 Android 逻辑显示尺寸，`native` 为 `false`。

`gps.set` 通过 Avo 的 Cuttlefish GNSS 设备设置运行中 VM 的经纬度，并可设置海拔（米）、水平精度（米）、速度（米/秒）及方向（以北为 0 度，顺时针）；省略时分别为 0、10、0、0。精度至少为 1 米，速度非负，方向为 0 至小于 360 度。单点速度表示瞬时状态，持续移动使用路线回放。`gps.get` 读取本次启动设置的完整覆盖值（包括路线当前值），`gps.reset` 停止发送覆盖坐标，Android 可继续使用缓存的定位。未设置覆盖值时各项为 `null`。

`gps.route` 在本次 VM 启动内播放本地 GPX/KML 文件并报告任务进度。有完整时间戳的轨迹按记录节奏播放，其余按 1.4 米/秒播放，`speed` 为倍率。`gps.route_status` 返回 `state`（`idle`、`playing`、`paused`、`finished` 或 `stopped`）和本圈 `progress`（0–1）。播放状态另带 `elapsed_s`、`duration_s`，单位为倍率换算前的路线秒数。`gps.route_control` 用 `paused` 暂停或继续，`gps.route_stop` 停在当前位置。设置或清除单点位置会结束轨迹任务。

`network.set` 在运行中设备切换 Android 的 VirtWifi 和 Avo 虚拟蜂窝，并通过 VMM 链路控制设置限速档位。`network.shaping.set` 在对应 Android VM 的虚拟网卡上设置出站丢包及 DNS 故障，需镜像支持 root 和 `tc/netem`。DNS 故障覆盖 TCP/UDP 53 和 TCP 853，应用自行发起的 HTTPS DNS 仍按普通流量处理。`network.proxy.*` 读写 Android 自己的全局 HTTP 代理，接受主机名或 IPv4 地址。网络设置（含代理）按设备保存并在下次启动时重应用。

未指定 Wi-Fi 设置的引擎启动时默认开启并连接 VirtWifi；通过 `network.set` 明确关闭的 Wi-Fi 会保持关闭。

`camera.set` 为下次启动保存设备的摄像头配置。前后均为 `default` 时使用系统摄像头。自定义模式下为各摄像头选择 `image`、`video`、`mac` 或 `none`，不能与 `default` 混用。Android 16 Cuttlefish `15581820` 首次使用自定义来源时，miko 从官方 AOSP 构建按需下载外部摄像头组件，为该设备配置 overlayfs，并自动重启设备；这需要联网、`adb root` 和镜像默认的 SELinux permissive 模式。其他镜像需要自带外部 V4L2 Camera HAL。Mac 摄像头可通过 `back_device` 和 `front_device` 指定设备 ID，省略或传空值使用 Mac 默认摄像头。`camera.get` 返回 `back` 和 `front`，自定义来源使用 `imagefile:`、`videofile:` 或 `mac:` 前缀。通过独立 CLI 启动时，可在 daemon 环境中设置 `MIKO_CAMERA_FEED_BIN` 指向 macOS 应用包内的 `Contents/MacOS/Miko`。

Android 16 的首次配置使用 `adb remount`，会关闭目标设备的系统分区校验。切回默认摄像头不会自动删除覆盖层或恢复校验，以免丢弃用户在同一覆盖层中的其他修改；可在 Root 管理中选择恢复原始系统，此操作会丢弃整个系统覆盖层的修改。

`battery.get`、`battery.set` 和 `battery.reset` 读写运行中设备的 Android 电量和充电来源，返回 `{level, charger}`。模拟值随本次运行结束。`sensor.shake` 触发短时加速度变化，Avo 传感器未连接时使用 Android 回放模式，并在结束后恢复先前读数。`fingerprint.enable` 启用镜像的 AOSP 虚拟指纹传感器，返回 `{restart_required}`。首次启用后需要重启设备，再到 Android 设置录入指纹。在已打开的录入界面调用 `fingerprint.touch` 并传 `enroll: true` 录入指定 ID，认证时省略 `enroll`。ID `0` 用于模拟未知指纹。每次调用模拟一次触碰，Android 虚拟指纹服务没有旧版模拟器的手动抬起命令。

`sensor.get` 和 `sensor.set` 支持加速度、陀螺仪、磁场、温度、距离、环境光、气压和湿度。设置时，设备以 Android SensorService 的 HAL 绕过回放模式保持这些传感器的当前或指定值；`sensor.reset`、设备停止或输入助手断连后恢复正常模式。需要具备 root shell 和该回放模式的可调试镜像；传感器不存在或模式不可用时返回错误。

`audio.inject` 将 WAV 或指定格式的原始 PCM 文件通过 Android 音频策略注入该设备的录音流，支持循环；`audio.stop` 或取消任务停止并释放路由。注入与 Mac 实时麦克风互斥，需要镜像提供 root shell 和音频回环能力。开始播放前应在 Android 应用中开始录音；音频路由只影响目标设备。

`device.list` 和 `device.details` 的 `boot_id` 标识设备当前启动代；停止时为 `null`，用于关联对应设备的后台任务。

`device.create` 和 `device.edit` 接受 `sync_mac_environment`，`device.details` 返回该设置。默认关闭。启用后，Guest Helper 在每次启动首次连接时应用 Mac 的时区、首选语言和深色模式。

`phone.gsm` 接收 `device` 和 `signal`（0–4），启用测试 SIM 并设置 LTE 信号强度，设备重启后恢复。`phone.sms` 向 Android 电话服务提交一条测试短信，须先启用测试 SIM；号码只接受数字和可选的前导 `+`，短信最多 70 个 UTF-16 单元。返回 `submitted: true` 表示已提交，不代表短信应用已保存或显示。`phone.call` 通过 Android Telecom 模拟来电、接听和挂断，不连接真实蜂窝网络，也不模拟基带通话。

`identity.get` 读取 Android 系统 Android ID 和可读取的 IMEI；Android 8 及以上应用可能读取各自的 Android ID。`identity.set` 需要完整 Root，为当前已安装应用写入指定的 16 位十六进制 ID，并重启 Android 框架；之后安装的应用会生成自己的 ID。

`memory_budget.get` 和 `memory_budget.set` 读取或设置设备总内存预算（Mac 物理内存的 10–100%；0 表示不限制，默认不限制）。后台按运行设备的配置内存之和检查新启动的设备；修改预算不会停止已运行设备。

`host.budget` 返回同口径的配置内存总量和预算，以及各运行中设备的配置内存、VMM 进程 CPU 百分比和常驻内存 MiB；进程采样不可用时对应值为 `null`。CPU 100% 约为一个逻辑核心，实测值不参与启动预算限制。

`device.create` 和 `device.edit` 接受 `root_enabled`，`device.details` 和 `device.list` 返回该设置。默认关闭，修改后在下次冷启动生效。首次启用时会为该设备生成独立的 `init_boot` 副本。

独立窗口通过 `avo.app_window_open` 在已运行设备的次级 scanout 上启动应用。响应包含 `boot_id`、`window_id`、`scanout`、`width`、`height` 和 `frame`。通过 `avo.app_window_info` 查询帧，通过 `avo.app_window_input` 发送触点坐标 `position: [x,y]`、Android `key`、`text` 或剪贴板 `paste`。`text` 通道（含 CJK / Emoji）使用 Guest Helper 备份设备剪贴板、注入后防抖恢复原剪贴板内容，避免污染 Android 剪贴板；剪贴板文本上限为 256 KiB。空触点请求抬起手指。`avo.app_window_close` 释放次级显示。

`avo.app_window_rotate` 接受相同的 `boot_id`、`window_id` 和 `scanout`，切换独立显示的横竖尺寸并返回更新后的显示信息；`avo.app_window_resize` 额外接受目标 `width`、`height`（宽度按 8 像素对齐，高度按 2 像素对齐，范围 320–2560），在窗口缩放时重连虚拟显示并通知同期跟随端同步尺寸。Android 会重新连接显示并恢复应用。

`avo.app_window_input` 也接受 `points`：最多 10 个 `{ "id": 数字, "x": 数字, "y": 数字 }` 对象，表示当前所有触点；坐标范围为 0–32767，空数组抬起全部手指。`points` 与单点 `position` 为两种提交方式。

独立窗口的 `key` 可配合 `key_down` 和可选 `key_meta` 发送按下、抬起及 Android 修饰键状态；省略 `key_down` 时保留一次完整按键行为。`key_name` 用于操作录制。断连或关闭窗口会释放该连接仍按住的键和触点。

`script.play` 可通过 `app_window` 指定 `boot_id`、`window_id` 和 `scanout`，将回放输入发送到独立应用画面；同步开启时，跟随设备的同包名独立画面也接收输入。

`avo.record_start` 同样可通过 `app_window` 指定录制来源；该录制只采集指定窗口的输入。

同步开启后，主控设备独立应用窗口的输入转发至跟随设备中相同包名的独立窗口；坐标适配使用两个独立窗口各自的画面尺寸，不受设备主屏方向影响。若跟随设备尚未开启该应用的独立窗口，守护进程会按需在离屏虚拟显示上为其打开对应应用后再转发输入，无需强制弹出前台桌面窗。跟随设备的本地输入默认锁定，可在 `avo.sync` 的 options 中通过 `lock_followers` 关闭；`jitter_ms` 可设置 0–20 毫秒随机转发延迟。停止同步或控制连接断开时释放跟随端触点。

`device.create` 和 `device.edit` 接受 `host_web_links`，`device.details` 返回生效值。自动默认只为唯一的日常设备开启，多设备或自动化设备关闭。修改后在下次启动时生效。`device.web_link` 携带 `device`、`boot_id` 和 `payload.url`。`device.notification.posted` 携带 `payload.notification {key,package,title,body,actions}`，其中 `actions` 的条目含 `index`、`title`、`reply` 和 `hint`；移除事件 `device.notification.removed` 携带 `payload.key`。`notification.action` 接收 `device`、`boot_id`、`key`、`index` 和可选的回复 `text`，仅对当前设备启动代生效。macOS 界面负责显示通知及打开网页。

`device.media` 携带设备、启动代及 `payload.media`，其中包含 Android 媒体元数据、播放状态、进度、可用控制和可选封面；无会话时为 null。`media.control` 接收 `device`、`boot_id`、`command` 和可选 `position_ms`，支持 play、pause、toggle、next、previous、stop 和 seek，仅控制指定设备当前启动代的媒体会话。

`microphone.get` 和 `microphone.set` 查询或设置运行设备的 Mac 实时麦克风开关。每台设备独立，默认关闭并在停止后复位。macOS 权限由前台应用申请；切换后 Android 应用需要重新开始录音。

`audio.output.get` 和 `audio.output.set` 查询或设置设备输出静音，设置随设备保存，下次启动继续生效。VMM 在播放队列启动前应用静音，运行中通过 `output-mute on|off` 切换宿主输出，不关闭麦克风；录屏音轨来自 VMM 内部采样，静音宿主输出不改变录屏音轨。未支持该命令的旧 VMM 需要更新。`audio.volume.get` 和 `audio.volume.set` 读取或设置设备 Android 媒体音量百分比（0–100）；设为 `0` 时同时开启宿主输出静音，设为大于 `0` 时解除静音并写入媒体流音量。

`system.activity` 返回指定运行设备的 Android 应用进程 CPU 累计时间、常驻内存和系统内存。设备处于空闲暂停时返回 `paused: true` 和空进程列表，不会为采样唤醒设备。

`device.list` 和 `device.details` 的 `disk_full` 表示 VMM 报告该设备的写入正在等待宿主磁盘空间；状态变化时发送 `device.disk_full`，包含设备、启动代和 `full`。空间恢复后 `full` 为 false，设备停止后状态清除；等待期间设备不会进入自动空闲暂停。

`dev.get` 和 `dev.set` 读取与设置触摸显示、指针位置、布局边界和动画倍率。倍率同时应用于窗口、转场和动画；布局边界使用 Android 的 `debug.layout` 属性，具体生效情况取决于镜像权限。

`widget.list` 在指定设备中安装并查询 miko 小组件宿主，返回 Android 的组件提供者。`widget.open` 接受 `device`、`provider`、`width`、`height` 和可选的 `slot`，创建独立显示并返回 `display` 和 `slot`。`widget.close` 接受显示的 `boot_id`、`window_id`、`scanout` 和 `slot`；默认删除组件，传 `remove: false` 保留组件绑定供下次恢复。触控使用现有 `avo.app_window_input`。

`image.inventory` 列出本地 Cuttlefish 镜像、所属位置及引用它们的设备。`image.remove` 只删除 miko 数据目录旁 `images` 目录中的直接子镜像，且后台会重新检查设备引用；外部镜像不由此命令删除。

`root.set` 在设备停止时切换 `none`、`adb`（Shell Root）或 `magisk`（完整 Root）。设置在下次启动时生效；Shell Root 要求镜像支持 `adb root`，完整 Root 首次启动时下载并配置 Magisk。`root.status` 和 `root.verify` 查看及验证 Shell Root 或设备级 Magisk Root。`device.props.get`、`device.props.set` 管理当前 Magisk 设备的构建属性；保存后需要冷启动才能生效，空属性集合恢复镜像默认值。属性由该设备的 Magisk 模块应用，不改变系统镜像或其他设备。

`root.system_write` 在运行中且支持 `adb root` 的镜像上使用 Android 的 overlayfs 管理系统分区：`enabled: true` 启用写入，首次可能返回 `restart_required: true`，重启后需再次调用；后续重启保留覆盖层内容，但需要再次启用写入。`enabled: false` 移除覆盖层，重启后丢弃其中的系统修改。`root.status` 的 `system_overlay` 为 `true` 表示覆盖层可写，为 `false` 表示覆盖层只读，为 `null` 表示没有检测到覆盖层或设备未运行。此操作只影响目标设备的独立磁盘。

`root.module.install` 检查本机 Magisk 模块 ZIP 并将其安装到指定的运行中 Root 设备，返回模块 ID 和 `restart_required: true`；调用方负责停止并重新启动设备。miko 界面在安装成功后执行设备重启。

`root.cacert.install` 和 `root.cacert.remove` 在运行中的 Magisk 设备上暂存系统 CA 证书更改，返回 `restart_required`；界面在需要时重启设备。`root.cacert.list` 与 `root.cacert.verify` 检查 Zygote 所见的系统证书库；应用仍可使用自己的证书策略。

`root.auto_grant` 为指定运行中的 Magisk 设备设置新 Root 请求的自动响应，并由 `root.status` 返回当前状态。关闭后保留已记录的单应用授权或拒绝；此设置不改变其他设备。

`image.offer` 返回默认推荐的 Android 15 ARM64 Cuttlefish 构建，`image.offers` 并发查询可下载的多个官方版本（如 Android 15、Android 16 与最新官方构建）；`image.install` 下载或释放指定构建、校验并解压到 miko 管理的镜像目录。下载可通过任务取消，未完成的临时文件会被清理。

`cache.list` 返回可清理下载缓存项及其逻辑大小；`cache.prune` 清理下载缓存和中断后遗留的镜像下载暂存目录，返回清理项数与字节数。镜像下载进行时清理会返回 `busy`，已安装镜像和设备数据不受影响。

## 命令参考

<!-- commands:begin (generated from commands.list; MIKO_UPDATE_DOCS=1 cargo nextest run -p miko protocol_doc) -->

### `app.*`

#### `app.copy_install`

Install an existing app on another running instance without copying its data · long-running (job) · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `target` | string | yes |  |
| `package` | string | yes |  |

#### `app.diagnose`

Check an installed package against the running Android system

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `package` | string | yes | Package name, e.g. `com.example.shop`. |

#### `app.health`

Check the primary process and last exit reason for a package

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `package` | string | yes | Package name, e.g. `com.example.shop`. |

#### `app.inspect`

Package name of an APK on this machine

| Param | Type | Required | Description |
|---|---|---|---|
| `apk` | string | yes | Path of the APK on this machine. |
| `language` | string |  | Preferred two-letter language for the application label. |

#### `app.instance.create`

Start source and new device, install package and OBBs without user data · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Source device. Only the app installation and OBBs are copied, not user data. |
| `target` | string | yes |  |
| `package` | string | yes |  |
| `display_name` | string |  |  |
| `agent_owned` | boolean |  |  |

#### `app.instance.launch`

Launch a package on the selected or preferred device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `package` | string | yes |  |
| `device` | string |  |  |

#### `app.instance.list`

Check which running devices have a package; report stopped devices as unknown

| Param | Type | Required | Description |
|---|---|---|---|
| `package` | string | yes |  |

#### `app.instance.preferences`

Read favorite packages and preferred devices

No params.

#### `app.instance.set`

Set favorite and/or preferred device for a package

| Param | Type | Required | Description |
|---|---|---|---|
| `package` | string | yes |  |
| `device` | string |  | Preferred device, or an empty string to clear the preference. |
| `favorite` | boolean |  |  |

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

### `audio.*`

#### `audio.inject`

Play audio into this device's Android microphone · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes | WAV file or signed 16-bit PCM file on the Mac. |
| `loop` | boolean |  |  |
| `sample_rate` | integer |  | Sample rate for raw PCM; omit for WAV. |
| `channels` | integer |  | Channel count for raw PCM. |

#### `audio.output.get`

Read the device output mute setting

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `audio.output.set`

Mute or unmute all device output

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `muted` | boolean | yes |  |

#### `audio.stop`

Stop microphone file playback

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `audio.volume.get`

Read the device output media volume percentage (0-100)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `audio.volume.set`

Set the device output media volume percentage (0-100)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `volume` | integer | yes | Output media volume percentage (0-100); 0 mutes device output. |

### `auto_pause.*`

#### `auto_pause.get`

Read the automatic idle pause interval

No params.

#### `auto_pause.set`

Set the automatic idle pause interval

| Param | Type | Required | Description |
|---|---|---|---|
| `minutes` | integer | yes |  |

### `avo.*`

#### `avo.app_window_close`

Release an app display

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |

#### `avo.app_window_info`

Read an app window's shared frame buffer

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |

#### `avo.app_window_input`

Send touch or an Android key to an app display

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |
| `position` | integer[] |  |  |
| `points` | AppWindowPoint[] |  |  |
| `key` | integer |  |  |
| `key_down` | boolean |  | Key state; omitted retains the legacy complete key press. |
| `key_meta` | integer |  | Android KeyEvent meta-state flags for a key event. |
| `key_name` | string |  | Name used for operation recordings. |
| `text` | string |  |  |
| `paste` | string |  | Clipboard text to paste into the app window. |

#### `avo.app_window_open`

Launch an installed app on its own Avo scanout

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `package` | string | yes |  |

#### `avo.app_window_resize`

Resize an app window's virtual display · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |
| `width` | integer | yes |  |
| `height` | integer | yes |  |

#### `avo.app_window_rotate`

Switch an app window between portrait and landscape · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |

#### `avo.clipboard_sync`

Sync Mac clipboard text to running Avo devices

| Param | Type | Required | Description |
|---|---|---|---|
| `text` | string | yes |  |
| `only_boot_id` | uuid |  |  |
| `except_boot_id` | uuid |  |  |
| `initialize` | boolean |  |  |

#### `avo.foreground`

Read the foreground Android app and home-screen status

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |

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

#### `avo.previews`

List available main or app displays without waking devices

| Param | Type | Required | Description |
|---|---|---|---|
| `package` | string |  | Only show existing windows of this package. Omit for the main displays. |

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
| `app_window` | AppWindowTarget |  |  |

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
| `hold_active` | boolean |  |  |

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
| `options` | SyncOptions |  | Coordinate mapping and event filters. Omit for the default settings on a new session. |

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

### `batch.*`

#### `batch.retry`

Retry one failed or cancelled device in the latest batch · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |
| `device` | string | yes |  |

#### `batch.status`

Read the latest device batch and per-device progress

No params.

#### `batch.submit`

Queue a batch of device operations · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `devices` | string[] | yes |  |
| `operation` | `start` \| `stop` \| `install` \| `clone` \| `delete` | yes |  |
| `interval_s` | integer |  |  |
| `apk` | string |  |  |

### `battery.*`

#### `battery.get`

Read Android battery state

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `battery.reset`

Restore Android battery readings

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `battery.set`

Simulate Android battery level and power

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `level` | integer | yes | Simulated charge between 0 and 100 percent. |
| `charger` | `none` \| `ac` \| `usb` \| `wireless` | yes |  |

### `cache.*`

#### `cache.list`

List reclaimable download cache

No params.

#### `cache.prune`

Clear reclaimable download cache · **destructive**

No params.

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
| `back` | `default` \| `none` \| `image` \| `video` \| `mac` | yes |  |
| `front` | `default` \| `none` \| `image` \| `video` \| `mac` | yes |  |
| `back_file` | string |  |  |
| `front_file` | string |  |  |
| `back_device` | string |  | The macOS camera unique ID. Omit to use the Mac's default camera. |
| `front_device` | string |  | The macOS camera unique ID. Omit to use the Mac's default camera. |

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

### `compatibility.*`

#### `compatibility.delete`

Remove one local compatibility assessment · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `compatibility.get`

Read one compatibility record

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `compatibility.list`

Filter local compatibility records by package or rating

| Param | Type | Required | Description |
|---|---|---|---|
| `package` | string |  |  |
| `rating` | integer |  |  |

#### `compatibility.save`

Save a local assessment; omit id and date for a new record

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid |  |  |
| `name` | string | yes |  |
| `package` | string | yes |  |
| `engine` | string | yes |  |
| `version` | string |  |  |
| `api` | string |  |  |
| `date` | number |  | Seconds since 2001-01-01 UTC, matching the desktop library. |
| `rating` | integer | yes | 0 unrated, 1 works, 2 partial, 3 does not run. |
| `note` | string |  |  |
| `details` | string |  |  |

### `dev.*`

#### `dev.get`

Read Android developer display options

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `dev.set`

Set Android developer display options · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `show_taps` | boolean | yes |  |
| `pointer_location` | boolean | yes |  |
| `layout_bounds` | boolean | yes |  |
| `animation_scale` | number | yes |  |

### `device.*`

#### `device.clone`

Clone a stopped Avo device and its persistent disks · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `name` | string |  |  |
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
| `host_web_links` | boolean |  | Default to enabled for one personal device, and disabled for multiple devices. |
| `root_enabled` | boolean |  | Enable Magisk Root at the first boot. Defaults to false. |
| `shell_root` | boolean |  | Start adbd as root on debuggable images. |

#### `device.create_from_profile`

Create a device using a hardware preset and display name

| Param | Type | Required | Description |
|---|---|---|---|
| `name` | string | yes |  |
| `image` | string | yes |  |
| `profile` | `cuttlefish` \| `pixel7` \| `pixel_tablet` |  |  |
| `width` | integer |  |  |
| `height` | integer |  |  |
| `cpus` | integer |  |  |
| `ram_mb` | integer |  |  |
| `density` | integer |  |  |
| `data_mb` | integer |  |  |
| `audio` | boolean |  |  |
| `root_mode` | `none` \| `adb` \| `magisk` |  |  |
| `agent_owned` | boolean |  |  |
| `adb_path` | string |  |  |
| `runtime_app` | string |  |  |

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
| `host_web_links` | boolean |  | Open Android web links in the Mac browser after the next start. |
| `root_enabled` | boolean |  | Enable Magisk Root at the next cold boot. |
| `audio_enabled` | boolean |  | Enable Android app media audio after the next cold boot. |

#### `device.list`

List saved Avo devices and their running state

No params.

#### `device.props.get`

Read configured build properties

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.props.set`

Set build properties for the next boot

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `props` | BuildProps | yes |  |

#### `device.reset`

Reset a stopped device's Android data · long-running (job) · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `device.restart`

Stop and start a running Avo device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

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

### `diagnostics.*`

#### `diagnostics.export`

Write a redacted diagnostics ZIP to the selected file · long-running (job) · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `destination` | string | yes |  |
| `include_android_log` | boolean |  |  |
| `overwrite` | boolean |  |  |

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

#### `file.sync.list`

Folder syncs and their state

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string |  | Only this device's syncs (name or id). |

#### `file.sync.resolve`

Resolve a conflict in a bidirectional folder sync · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | string | yes | Sync id (`file.sync.list`), or its first characters when they name one sync. |
| `path` | string | yes | Relative path of the conflicted file inside the synced folder. |
| `resolution` | `keep_local` \| `keep_remote` \| `keep_both` | yes | How to resolve the conflict (`keep_local`, `keep_remote`, or `keep_both`). |

#### `file.sync.start`

Keep a folder on this machine synced with a running device (one-way or bidirectional) · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id (must be running). |
| `local` | string | yes | Folder on this machine (an absolute path). |
| `remote` | string |  | Folder on the device; default `/sdcard/Download/<the local folder's name>`. |
| `direction` | `one_way` \| `bidirectional` |  | Sync direction: `one_way` (host to device, default) or `bidirectional`. |
| `ignore` | string[] |  | More file or folder names to skip at any depth (exact names, not patterns), besides `.git`, `node_modules` and `.DS_Store`. |
| `no_default_ignore` | boolean |  | Sync `.git`, `node_modules` and `.DS_Store` too. |
| `max_files` | integer |  | Refuse a folder with more files than this, after skips (default 10000). |
| `auto_resume` | boolean |  | Resume on the next device boot using the saved sync baseline. |

#### `file.sync.stop`

Stop a folder sync

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | string | yes | Sync id (`file.sync.list`), or its first characters when they name one sync. |

### `fingerprint.*`

#### `fingerprint.enable`

Enable the AOSP virtual fingerprint sensor

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `fingerprint.touch`

Touch the AOSP virtual fingerprint sensor

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `finger` | integer | yes | Virtual finger ID. Use 0 to test an unrecognized finger. |
| `enroll` | boolean |  | Prepare this ID for enrollment in Android Settings before touching. |

### `flow.*`

#### `flow.control`

Pause, resume, step or stop a workflow

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `command` | string | yes |  |
| `start_at` | integer |  | Required for reschedule. Unix timestamp, up to 24 hours from now. |
| `run_id` | uuid |  | Restrict the command to the observed workflow run. |

#### `flow.delete`

Delete one managed workflow · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `flow.find`

Preview a locator without injecting input

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `locator` | Locator | yes |  |

#### `flow.get`

Read a workflow for editing or flow.run

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `flow.history`

Page through completed local workflow reports

| Param | Type | Required | Description |
|---|---|---|---|
| `limit` | integer |  | Maximum reports, newest first (default 50, maximum 200). |
| `offset` | integer |  |  |

#### `flow.list`

List managed workflows without reading arbitrary files

No params.

#### `flow.report`

Read a run report and failure screenshot location

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `flow.run`

Run a conditional workflow on one device · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `flow` | Flow | yes |  |
| `start_paused` | boolean |  |  |
| `breakpoints` | integer[] |  | One-based top-level nodes to pause before. |
| `start_at` | integer |  | One-time start on this boot, in Unix seconds. |
| `failure_screenshot` | boolean |  |  |
| `screenshots` | boolean |  |  |

#### `flow.save`

Validate and save a managed workflow

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid |  | Omit to create a new managed workflow. Only existing IDs can be updated. |
| `flow` | Flow | yes |  |

#### `flow.schedules`

List pending workflows across all running devices

No params.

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

### `gamepad.*`

#### `gamepad.delete`

Delete a controller profile · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `name` | string | yes |  |
| `vendor` | integer |  |  |
| `product` | integer |  |  |
| `package` | string |  |  |

#### `gamepad.get`

Read a controller profile by hardware and optional package

| Param | Type | Required | Description |
|---|---|---|---|
| `name` | string | yes |  |
| `vendor` | integer |  |  |
| `product` | integer |  |  |
| `package` | string |  |  |

#### `gamepad.list`

List saved controller tuning profiles

No params.

#### `gamepad.save`

Save stick sensitivity, inversion, deadzones and trigger threshold

| Param | Type | Required | Description |
|---|---|---|---|
| `controller` | Controller | yes |  |
| `tuning` | Tuning | yes |  |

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

#### `gps.route`

Play a GPX or KML route through Avo GNSS · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes | Path to a local GPX or KML file. |
| `speed` | number |  | Multiplier of the recorded pace, or walking pace for untimed files. |
| `loop` | boolean |  |  |

#### `gps.route_control`

Pause or resume the current route

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `paused` | boolean | yes |  |

#### `gps.route_status`

Read route playback and progress

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `gps.route_stop`

Stop a route at its current position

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
| `altitude` | number |  | Altitude in metres, default 0. |
| `accuracy` | number |  | Horizontal accuracy in metres, default 10. |
| `speed` | number |  | Speed in metres per second, default 0. |
| `bearing` | number |  | Bearing in degrees clockwise from north, default 0. |

### `host.*`

#### `host.budget`

Read the device memory budget and VMM resource usage

No params.

### `identity.*`

#### `identity.get`

Read the Android system ID and available IMEI

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `identity.set`

Change installed apps' Android IDs and restart Android · long-running (job) · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `android_id` | string | yes | Sixteen hexadecimal digits; restarts Android and updates installed apps. |

### `image.*`

#### `image.add`

Register an unpacked local image

| Param | Type | Required | Description |
|---|---|---|---|
| `image_dir` | string | yes | Directory containing an unpacked Cuttlefish arm64 image. |

#### `image.install`

Download and install an official Cuttlefish image · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `build` | string | yes |  |

#### `image.inventory`

List images and their device usage

No params.

#### `image.list`

List local Cuttlefish images

No params.

#### `image.offer`

Find the recommended official Cuttlefish image

No params.

#### `image.offers`

List downloadable official Cuttlefish image versions

No params.

#### `image.remove`

Remove an unused managed image · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `image` | string | yes |  |
| `source` | string | yes |  |
| `root` | string | yes |  |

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

#### `media.control`

Control the current Android media session

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `boot_id` | uuid | yes |  |
| `command` | string | yes |  |
| `position_ms` | integer |  |  |

#### `media.record`

Record the current Android display to a silent MP4 without a player window · long-running (job) · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes | Absolute path to a new MP4 on the host. |
| `seconds` | integer |  | Duration in seconds (default 10). |

#### `media.screenshot`

Save the current Android display as a PNG

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes |  |

#### `media.screenshots`

Capture main displays as PNG files in a new local directory · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `devices` | string[] | yes |  |

### `memory_budget.*`

#### `memory_budget.get`

Read the device memory budget

No params.

#### `memory_budget.set`

Set the device memory budget

| Param | Type | Required | Description |
|---|---|---|---|
| `percent` | integer | yes | Percentage of host physical memory, or 0 to disable the limit. |

### `microphone.*`

#### `microphone.get`

Read the running device's Mac microphone setting

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `microphone.set`

Enable or disable the Mac microphone for a running device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `enabled` | boolean | yes |  |

### `network.*`

#### `network.get`

Read Avo connectivity and speed

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `network.proxy.clear`

Clear the guest's HTTP proxy

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `network.proxy.get`

Read the guest's HTTP proxy

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `network.proxy.set`

Set the guest's HTTP proxy

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `host` | string | yes |  |
| `port` | integer | yes |  |

#### `network.set`

Set Avo Wi-Fi, cellular data or link speed

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `wifi` | boolean |  |  |
| `mobile` | boolean |  |  |
| `profile` | `full` \| `nr` \| `lte` \| `hspa` \| `umts` \| `edge` \| `gprs` |  |  |

#### `network.shaping.get`

Read Avo link loss and DNS settings

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `network.shaping.set`

Configure loss and DNS on the Avo guest link

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `loss_pct` | number |  |  |
| `dns` | `normal` \| `slow` \| `fail` |  |  |
| `dns_delay_ms` | integer |  |  |

### `notification.*`

#### `notification.action`

Perform an Android notification action

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `boot_id` | uuid | yes |  |
| `key` | string | yes |  |
| `index` | integer | yes |  |
| `text` | string |  |  |

### `phone.*`

#### `phone.call`

Simulate an Android Telecom incoming call

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `action` | string | yes | incoming, accept, or end. |
| `number` | string |  | Caller number for an incoming call. |

#### `phone.gsm`

Set the test SIM signal strength

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `signal` | integer | yes |  |

#### `phone.sms`

Inject a test SMS into the Android telephony service

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `from` | string | yes | Sender number, with an optional leading plus. |
| `text` | string | yes | SMS text, up to 70 UTF-16 code units. |

### `profile.*`

#### `profile.list`

List hardware presets and their defaults

No params.

### `root.*`

#### `root.auto_grant`

Set Magisk automatic Root authorization · locks the device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `enabled` | boolean | yes |  |

#### `root.cacert.install`

Stage a system CA certificate on a Magisk device · long-running (job) · locks the device · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes |  |

#### `root.cacert.list`

List miko system CA certificates

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `root.cacert.remove`

Remove a miko system CA certificate · long-running (job) · locks the device · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `cert` | string | yes |  |

#### `root.cacert.verify`

Verify miko certificates in the system store

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `root.module.install`

Install a Magisk module for the next device boot · long-running (job) · locks the device · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `path` | string | yes | Path to a Magisk module ZIP on the Mac. |

#### `root.set`

Set the device Root mode

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `mode` | string | yes | Root mode: none, adb (Shell Root), or magisk (Full Root). |

#### `root.status`

Read the Avo device Root status

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `root.system_write`

Enable system overlay writes or restore the original system · long-running (job) · locks the device · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `enabled` | boolean | yes |  |

#### `root.verify`

Verify Magisk Root on a running device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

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
| `app_window` | AppWindowTarget |  | Optional independent app display to receive playback input. |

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

### `sensor.*`

#### `sensor.get`

Read an Android sensor

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `sensor` | string | yes |  |

#### `sensor.reset`

Restore normal Android sensor readings

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sensor.set`

Override an Android sensor using replay

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `sensor` | string | yes |  |
| `values` | number[] | yes |  |

#### `sensor.shake`

Shake the Avo virtual device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

### `settings.*`

#### `settings.get`

Read default device policies

No params.

#### `settings.set`

Update default device policies

| Param | Type | Required | Description |
|---|---|---|---|
| `default_root_mode` | `none` \| `adb` \| `magisk` |  | Default Root mode for new devices: none, adb, or magisk. |
| `budget_percent` | integer |  | Percentage of host physical memory, or 0 to disable the limit. |
| `auto_hibernate_minutes` | integer |  | Minutes of inactivity before pausing idle devices, or 0 to disable. |

### `sync.*`

#### `sync.add_follower`

Add a synchronized device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sync.pause_follower`

Pause forwarding to one follower and release synchronized input

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sync.preset.delete`

Remove one multi-engine preset · **destructive**

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `sync.preset.get`

Get a multi-engine preset

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |

#### `sync.preset.launch`

Start preset members and open the app on the leader or all members when syncing · long-running (job)

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid | yes |  |
| `synchronize` | boolean |  | Enable input forwarding after starting all members. Defaults to false. |

#### `sync.preset.list`

List multi-engine presets

No params.

#### `sync.preset.save`

Create or update a preset by ID, including leader and followers

| Param | Type | Required | Description |
|---|---|---|---|
| `id` | uuid |  |  |
| `name` | string | yes |  |
| `leader` | string | yes |  |
| `followers` | string[] | yes |  |
| `options` | SyncOptions |  |  |
| `app` | App |  |  |

#### `sync.remove_follower`

Remove a synchronized device

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sync.resume_follower`

Resume forwarding new events to one paused follower

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sync.set_leader`

Switch the synchronization leader

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `sync.set_options`

Update synchronization options

| Param | Type | Required | Description |
|---|---|---|---|
| `options` | SyncOptions | yes |  |

#### `sync.start`

Synchronize running devices by name

| Param | Type | Required | Description |
|---|---|---|---|
| `leader` | string | yes |  |
| `followers` | string[] | yes |  |
| `options` | SyncOptions |  |  |

#### `sync.status`

Read the current device synchronization session

No params.

#### `sync.stop`

End the input synchronization session

No params.

### `system.*`

#### `system.activity`

Read a running Android device's process and memory usage

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

### `widget.*`

#### `widget.close`

Remove an Android widget display

| Param | Type | Required | Description |
|---|---|---|---|
| `boot_id` | uuid | yes |  |
| `window_id` | uuid | yes |  |
| `scanout` | integer | yes |  |
| `slot` | uuid | yes |  |
| `remove` | boolean |  |  |

#### `widget.list`

List Android widget providers

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes | Device name or id. |

#### `widget.open`

Open an Android widget in its own display

| Param | Type | Required | Description |
|---|---|---|---|
| `device` | string | yes |  |
| `provider` | string | yes |  |
| `width` | integer | yes |  |
| `height` | integer | yes |  |
| `slot` | uuid |  |  |
<!-- commands:end -->

## 变更记录

- 2026-12-14 已有同步会话时 `sync.preset.launch` 返回 `busy` 并保留原会话。要求同步且指定应用时，所有成员均须进入该应用。`app.instance.set` 设置默认设备前检查运行和安装状态。`flow.validate/save/run` 拒绝顶层无节点的流程。

- 2026-12-14 新增 `flow.list/get/save/delete/history/report/schedules`，流程库按 UUID 管理，运行 ID 与新报告目录名一致。新报告增加 `device`。历史查询按完成时间倒序，默认 50 条，最多 200 条。
- 2026-12-14 新增 `sync.preset.list/get/save/delete/launch`、`media.screenshots`、`compatibility.list/get/save/delete` 和 `gamepad.list/get/save/delete`。新增 `app.instance.create/list/set/preferences/launch`。写入成功后通过 `device.library_changed` 通知桌面端，载荷为 `{"method":"命令名"}`。详情见 [MCP 使用说明](mcp.md)。

- 2026-12-13：增加 `app.health {device, package}`。返回 `boot_id`、包名对应的主进程是否存在（`running`）和 `last_exit_reason`。进程存在或没有退出记录时，退出代码为 `null`。历史退出原因不能单独证明本次闪退。
- 2026-12-13：增加 `sync.pause_follower` 和 `sync.resume_follower`，参数均为 `{device}`。`sync.status` 的每个跟随端增加布尔字段 `paused`，`avo.sync_status` 增加暂停列表 `paused`。
- 2026-12-13：`flow.status` 和 `flow.control` 返回的活动任务增加 `name`、`run_id` 和 `start_at`（Unix 秒，非等待定时时为空）。`flow.control` 可附带 `run_id` 防止操作到替换后的任务。等待中可用 `start_now` 或 `reschedule`，后者还需传入未来 24 小时内的 `start_at`。设备关机、重启或超过预约时间 60 秒未能启动时终止等待。

- 2026-12-13：新增 `app.diagnose {device, package}`。返回运行中设备的 Android API、ABI、应用版本及最低和目标 API、主 ABI 匹配结果、桌面启动入口、Google Play 服务安装情况和最近的进程退出原因代码。无法确定主 ABI 时 `abi_match` 为 `null`。没有退出记录时 `last_exit_reason` 为 `null`。
- 2026-12-13：`sync.status` 及返回同步会话的命令新增 `forwarded`，按至少有一个跟随端成功接收的事件数统计。每个跟随端的 `counters.forwarded` 和 `counters.dropped` 分别记录实际转发和因占用或出错而跳过的事件。独立应用转发失败时 `status` 返回 `{state:"error",message}`，下次成功转发后恢复 `ready`。
- 0.3：设备中心依赖下列预设、诊断、同步与批量命令。连接 0.2 后台时提示先完成任务、停止引擎并退出旧后台。
- 2026-12-12：新增 OCR 定位器 `{"type":"ocr","text":"领取奖励"}`，在设备主屏精确匹配整行文字。多处匹配会报错。`flow.run` 支持 `breakpoints`（从 1 开始的顶层节点序号）、`start_at`（未来 24 小时内的 Unix 秒时间戳）和 `failure_screenshot`（默认关闭）。等待定时启动时 `flow.status` 的 `node` 为 `scheduled`。
- 2026-12-12：新增 `flow.find`，输入 `device` 与 `locator`，仅返回归一化 `point` 或 `null`，不注入操作。流程支持 `{"type":"color","point":{"x":0.5,"y":0.5},"rgb":[255,136,0],"tolerance":10}`，坐标范围 0–1，RGB 各通道和容差范围 0–255。诊断 ZIP 的 `report.json` 增加设备配置、VMM CPU 和 RSS 快照。
- 2026-12-12：新增 `avo.previews`，按设备 ID 返回可读取的 `boot_id`、`frame` 和 `rotation`。默认读取主屏，指定 `package` 时仅列出该应用已打开的独立显示，另含窗口 ID、scanout 和尺寸。跳过忙碌或无画面的设备，不唤醒设备或启动应用。
- 2026-12-10：新增 `audio.volume.get` 和 `audio.volume.set`，支持按百分比（0–100）读取和调整运行中或已保存设备的输出音量；`0` 同步静音宿主输出，大于 `0` 时自动解除静音并恢复媒体流音量。

- 2026-12-02：新增 `profile.list` 和 `device.create_from_profile`，支持按显示名及预设创建设备，显式传入的硬件参数优先。`device.clone` 仅给出 `display_name` 时自动生成目标设备 ID；原有显式 ID 调用继续可用。
- 2026-12-02：`diagnostics.export` 生成本地 ZIP；目标为绝对路径，覆盖已有文件需指定 `overwrite`。默认仅收集宿主与设备日志；显式启用 Android 日志时跳过停机和暂停设备。结果包含保存路径及 Android 日志是否部分缺失。

- 2026-12-02：新增按设备名操作的 `sync.*` 会话命令。增删成员、切换主控及设置选项由 daemon 串行处理。会话修改后发送 `device.sync.changed`，客户端可重读 `sync.status`。移除最后一个跟随设备会结束会话；现有按 boot ID 调用的 `avo.sync` 继续可用。
- 2026-12-02：`batch.submit` 支持 start、stop、install、clone、delete，返回含任务 `id`、`running` 及逐设备 `rows` 的快照。`batch.status` 可在同一 daemon 生命周期内重连后查询最近一批。通过 `jobs.cancel` 取消，已开始的操作保留实际结果；`batch.retry` 使用最近的任务 ID 和设备名重试失败或取消项。

- 2026-12-01：`app.inspect` 可按 `language` 返回 APK 的应用名称 `name`。`file.install` 为单 APK 报告 Android 安装阶段，并在成功时返回 `package`，与分包安装一致。
- 2026-12-01：`file.sync.list` 和 `file.sync.conflict` 的冲突条目增加 `local_size`、`remote_size`，以字节表示两侧文件大小。
- 2026-12-01：新增异步命令 `device.restart`，在同一任务中停止并重新启动指定引擎。`device.details.disk_usage` 返回设备目录已分配的字节数，APFS 克隆可能共享数据块。`app.copy_install` 同时复制 APK 分包与 OBB 扩展文件。成功安装、卸载或复制应用后，目标引擎发送 `device.apps.changed`。

- 0.2 `device.list` 和 `device.details` 增加 `starting`，准备磁盘和等待 Android 就绪期间为真。启动开始、完成或失败时均发送 `device.changed`。
- 0.2 设备列表、详情和镜像目录返回镜像元数据中的 `api`，未知时为 `null`。独立应用窗口的 `rotation` 表示 Android 次级显示相对于物理帧的旋转方向，以四分之一圈计。输入坐标仍使用物理帧方向。
- 0.2 `avo.clipboard_sync` 的可选参数 `initialize` 用于连接时同步，只向本次启动尚未写入且当前为空的剪贴板写入，返回实际更新数量。

- 0.2 恢复 `file.sync.start` / `list` / `stop` / `resolve` 和停机设备 `device.reset`，同步按设备启动代隔离。
- 0.2 增加按设备保存的 `audio.output.get` / `audio.output.set`，控制宿主上的设备输出静音。
- 0.2 `root.set` 支持在设备停止时选择 `magisk`，在下次启动时配置完整 Root。
- 0.2 增加次级 scanout 窗口命令、设备网页转发设置、Android 通知、网页及应用变更事件。`app.list` 优先从 Android 读取实际应用名称和图标。
- 0.2 通知事件增加操作按钮与回复元数据，新增 `notification.action` 执行按钮或提交回复。
- 0.2 设备列表增加空闲暂停状态，新增 `auto_pause.get` / `auto_pause.set`；`avo.status` 支持窗口保持设备活跃的 `hold_active` 参数。

- 0.2 增加无窗口录屏 `media.record` 任务，成功时返回 `path`、`bytes` 和 `audio: false`。支持 `jobs.cancel` 取消。原生手柄反馈通过 `device.gamepad.feedback` 事件发布 `device`、`boot_id` 和 `vibrating`。

- 0.2 增加 `avo.foreground`，按 `boot_id` 返回 Android 前台应用包名和桌面标记。前台应用或桌面无法识别时，对应字段为 `null`。

- 0.2 `avo.sync` 接受可选 `options`。`adaptation` 支持 `stretch`（默认）和 `letterbox`。`sync_keyboard`、`sync_text`、`sync_tool_keys` 默认开启，分别控制键盘、文本与粘贴、系统键转发。触控与手柄继续同步。用相同主从启动参数传入新选项即可更新当前会话。`avo.sync_status` 返回 `options` 和 `forwarded`，后者统计至少成功转发至一个跟随端的输入事件，清理用的 `release` 不计入。

- 0.2 增加按设备保存的 `root_enabled`，支持创建和停机编辑时设置 Magisk Root。

- 0.2 增加停机设备编辑和删除、Guest Helper 剪贴板及控件树、共享内存截图与播放器编辑快捷键。控件树保留 XML 兜底。

- 0.2 为设备创建和停机克隆添加可选显示名称，设备详情提供可用的 ADB 序列号，旋转支持指定方向。

- 0.2 扩展设备硬件配置，增加本地镜像目录、停机克隆、屏幕旋转和操作录制命令。播放器状态返回 Android 显示方向。
- 0.2 修复启动期间关闭 daemon 和 ADB 断线恢复。`avo.input` 的 `text` 支持 UTF-8，必要时经 Android 剪贴板输入。
- 0.2 切换到 Avo 设备注册和运行时连接。移除旧版 AVD、gRPC、快照、休眠、设备池与 Root 命令。现有设备需要用 Cuttlefish 镜像重新创建。
- 0.2 增加 Avo GPS 路线播放、播放状态及控制命令，以及每台设备的网络开关、限速、丢包、DNS 和 HTTP 代理命令。
- 0.1 增加 Avo 开发版的共享内存显示、输入和同步命令，以及无窗口截图。
