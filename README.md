# Yurain

<p align="center">
  <img src="Resources/AppIcon-1024.png" width="144" alt="Yurain app icon">
</p>

Yurain 是一款轻量的 macOS 菜单栏工具，用来查看 USB‑C 与 MagSafe 端口状态、读取系统公开的线缆能力，并按设备偏好阻止 Mac 因空闲而自动睡眠。

> 当前版本：1.0.9 · 支持 macOS 13 及以上 · Apple Silicon

<p align="center">
  <a href="https://github.com/Twind2/Yurain/stargazers"><img src="https://img.shields.io/github/stars/Twind2/Yurain?style=flat-square&logo=github" alt="GitHub Stars"></a>
  <a href="https://github.com/Twind2/Yurain/releases"><img src="https://img.shields.io/github/downloads/Twind2/Yurain/total?style=flat-square" alt="GitHub Downloads"></a>
  <a href="https://github.com/Twind2/Yurain/releases/latest"><img src="https://img.shields.io/github/v/release/Twind2/Yurain?style=flat-square" alt="Latest Release"></a>
</p>

<p align="center">
  <img src="pic/yurain-overview.png" width="45%" alt="Yurain 运行控制与端口状态">
  <img src="pic/yurain-cable-details.png" width="45%" alt="Yurain 线缆详情">
</p>

## 功能

- 固定显示物理 USB‑C 端口，不因设备插拔顺序交换位置。
- 插拔事件会立即触发刷新；菜单展开时每 0.5 秒更新实时功率，后台使用 3 秒低频兜底。
- 显示系统公开的 E‑Marker、VID/PID、XID、Cable VDO、额定电流、功率和数据能力。
- 在同一个菜单页面查看格式化线缆详情，不额外打开窗口。
- 支持 MagSafe 充电器额定功率、协商参数和实时输入详情。
- 记住每台设备的“插入时自动保活”偏好。
- 可为每台输入设备记录“插入时自动开启合盖继续运行”偏好。
- 提供独立的全局保活开关，手动操作不会修改设备偏好。
- 可以熄灭显示器并继续运行任务。
- 支持设备插拔通知、开机启动、电源限制和低电量保护。
- 可在设置中授权并手动开启“合盖继续运行”；此选项默认关闭。
- 菜单栏图标右键可关闭屏幕、关闭保活或退出应用。
- 可从 GitHub Releases 检查并打开最新版本。

## 保活逻辑

端口卡片旁的“保活”只保存该设备的自动行为：设备下次真正插入时，Yurain 会自动开启全局保活。

端口卡片旁的“插入后合盖继续”独立保存该设备的偏好：设备下次真正插入时，Yurain 会自动开启“合盖继续运行”；取消偏好不会修改其他设备记录。

顶部“全局保活”控制当前状态，与设备偏好相互独立。手动关闭后，普通刷新或 USB 重新枚举不会再次开启；已标记设备拔出再插入时才会重新触发。

普通保活使用 macOS 的 `PreventUserIdleSystemSleep` 电源断言，只阻止空闲系统睡眠。“合盖继续运行”通过用户批准的系统级辅助程序调用 `pmset disablesleep`；合盖后屏幕会关闭，但 Mac 和后台任务继续运行。Yurain 会读取 `pmset -g live` 确认真正状态，并在低电量、断开触发设备、退出或辅助程序失联时恢复正常睡眠。

“合盖继续运行”会停用所有系统睡眠。开启时不要将 Mac 放入包内，以免持续发热和耗电。

## 安装

1. 从 [Releases](https://github.com/Twind2/Yurain/releases) 下载最新的 ZIP。
2. 解压并将 `Yurain.app` 移入“应用程序”。
3. 首次运行时按 macOS 提示授权通知；也可以在 Yurain 设置中发送测试通知。

发布包应使用有效的开发者签名；未签名或临时签名的构建仅适合本机开发，不要授权其中的电源辅助程序。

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
```

正式构建需要设置 Developer ID Application 签名身份：

```sh
YURAIN_CODESIGN_IDENTITY="Developer ID Application: ..." ./build.sh
```

正式发布给其他用户时，还需要使用 Apple 公证并将票据装订到 App。先用 `xcrun notarytool store-credentials` 保存公证凭据，再执行：

```sh
YURAIN_CODESIGN_IDENTITY="Developer ID Application: ..." \
YURAIN_NOTARY_PROFILE="你的公证凭据名称" ./release.sh
```

`release.sh` 会构建、签名、上传公证、装订票据并生成 `dist/releases/Yurain-版本号.zip`。用户首次开启合盖继续运行时，仍需在系统设置中批准 Yurain 电源辅助程序。

本机测试或无 Developer ID 时，也可以生成带电源辅助程序的 ad-hoc 包；该包没有公证。接收者需要先解压并将 App 移入“应用程序”，右键选择“打开”；首次开启合盖运行时，再按提示到系统设置批准电源辅助程序：

```sh
YURAIN_ALLOW_ADHOC_BUILD=1 ./build.sh
```

也可以直接生成可分享的 ad-hoc ZIP：

```sh
./release.sh
```

ad-hoc 包中的 Helper 无法验证 XPC 调用方，只适合知情用户使用，不能当作受信任的正式发布包。若只需要不带 Helper 的本机测试包，可设置 `YURAIN_ALLOW_INSECURE_ADHOC_HELPER=0`。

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
