# Yurain

<p align="center">
  <img src="Resources/AppIcon-1024.png" width="144" alt="Yurain app icon">
</p>

Yurain 是一款轻量的 macOS 菜单栏工具，用来查看 USB‑C 与 MagSafe 端口状态、读取系统公开的线缆能力，并按设备偏好阻止 Mac 因空闲而自动睡眠。

> 当前版本：1.0.4 · 支持 macOS 13 及以上 · Apple Silicon

## 功能

- 固定显示物理 USB‑C 端口，不因设备插拔顺序交换位置。
- 插拔事件会立即触发刷新；菜单展开时每 0.5 秒更新实时功率，后台使用 3 秒低频兜底。
- 显示系统公开的 E‑Marker、VID/PID、XID、Cable VDO、额定电流、功率和数据能力。
- 在同一个菜单页面查看格式化线缆详情，不额外打开窗口。
- 支持 MagSafe 充电器额定功率、协商参数和实时输入详情。
- 记住每台设备的“插入时自动保活”偏好。
- 可为每台输入设备记录“插入时自动开启合盖不休眠”偏好。
- 提供独立的全局保活开关，手动操作不会修改设备偏好。
- 可以熄灭显示器并继续运行任务。
- 支持设备插拔通知、开机启动、电源限制和低电量保护。
- 可在设置中手动开启“合盖不休眠”增强保活；此选项默认关闭。
- 菜单栏图标右键可关闭屏幕、关闭保活或退出应用。

## 保活逻辑

端口卡片旁的“保活”只保存该设备的自动行为：设备下次真正插入时，Yurain 会自动开启全局保活。

端口卡片旁的“合盖”独立保存该设备的合盖偏好：设备下次真正插入时，Yurain 会自动开启“合盖不休眠”；取消偏好不会修改其他设备记录。

顶部“全局保活”控制当前状态，与设备偏好相互独立。手动关闭后，普通刷新或 USB 重新枚举不会再次开启；已标记设备拔出再插入时才会重新触发。

Yurain 默认使用 macOS 的 `PreventUserIdleSystemSleep` 电源断言，只阻止空闲系统睡眠。用户在设置中手动开启“合盖不休眠”后，保活运行期间还会申请 `PreventSystemSleep` 断言；显示器仍可熄灭。合盖效果可能受 Mac 型号、供电状态及系统策略限制。

## 安装

1. 从 [Releases](https://github.com/Twind2/Yurain/releases) 下载最新的 ZIP。
2. 解压并将 `Yurain.app` 移入“应用程序”。
3. 首次运行时按 macOS 提示授权通知；也可以在 Yurain 设置中发送测试通知。

当前发布包使用临时签名，尚未经过 Apple 公证。在其他 Mac 上首次打开时，可能需要在“系统设置 → 隐私与安全性”中允许打开。

## 使用

- 左键菜单栏图标：查看端口并操作全局保活。
- 点击设备旁“保活”：保存或取消该设备的自动保活偏好。
- 点击端口底部线缆摘要：进入详细信息页面。
- 右键菜单栏图标：关闭屏幕、关闭当前保活或退出 Yurain。

## 从源码构建

需要 macOS 13+、Apple Silicon 和 Xcode Command Line Tools。

```sh
git clone https://github.com/Twind2/Yurain.git
cd Yurain
./build.sh
```

构建结果位于 `dist/Yurain.app`

## 隐私

Yurain 在本机通过 IOKit、HPM 和系统电源接口读取端口信息。应用不会自动上传设备、线缆、功率或诊断数据，也不包含分析 SDK。

## 数据限制

Yurain 只能展示 macOS 与连接硬件实际公开的数据：

- 没有 E‑Marker 的线缆不会提供 VID、XID 或 Cable VDO。
- 部分转接器、充电器和设备不会公开完整 PD 能力。
- XID 仅表示线缆声明的认证编号；没有可靠登记信息时，Yurain 会显示“未核验”，不会判断线缆真假。
- MagSafe 不使用 USB‑C E‑Marker，因此详情字段与 USB‑C 线缆不同。

## 版本记录

参见 [CHANGELOG.md](CHANGELOG.md)。
