# Root 模式

## Avo 设备

在「新建设备」或已停止设备的「设备配置」中打开「启用 Root」。默认关闭，保存后在下次冷启动生效。第一次启用需要支持调试 `su` 的 Cuttlefish 镜像。miko 从官方发布页下载固定版本的 Magisk APK，校验 SHA-256，然后在该设备内用官方脚本修补独立的 `init_boot` 副本并重启。Magisk 管理器在设备内逐应用处理授权，ADB shell 账号可用于调试。

修补后的文件保存在设备自身的 `disks` 目录，按原始 `init_boot` 的 SHA-256 与 Magisk 版本复用。关闭开关后，设备使用原版 `init_boot` 冷启动，镜像原有的调试 `su` 和设备的用户数据仍可用。Magisk 管理器如已安装，仍保留在设备的用户数据中。

CLI 可保存同一个开关，随后启动设备。

```bash
miko call device.edit '{"device":"pixel","root_enabled":true}'
miko device start pixel
```

Magisk 使用 GPL-3.0-or-later，miko 执行经校验的官方发布件内的修补脚本。版本、下载地址和校验值见[固定版本记录](../assets/magisk-pins.toml)，源码见 [Magisk](https://github.com/topjohnwu/Magisk)。
