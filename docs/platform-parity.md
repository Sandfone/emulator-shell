# 两个平台的功能差距

记录在一个平台上已经做好、另一个平台还没做的功能，方便排期补齐。每补齐一项，就把它从这里删掉。

两边实现方式不同但功能对等的地方（帧传输、声音、关机、菜单位置等），在 README 的
[Differences from macOS](../README.md#differences-from-macos) 里说明，这里不重复。

对照的是 2026-11-21 的代码：macOS 一侧包括工作区里尚未提交的改动（下文标为“未提交”）。

## macOS 已有，Windows 还没有

### 电视外观能加载

- **macOS**：`DeviceSkin.framePart` 读取主布局里放在屏幕旁边的那一段作为外框，名字是什么都可以。（未提交）
- **Windows**：`Device/DeviceSkin.cs` 只认 `parts.portrait`。电视外观（`tv_720p`、`tv_1080p`、`tv_4k`）的外框那一段叫
  `landscape`，所以电视设备在 Windows 上启动会报“不支持的外观布局”。预览图（`SkinGeometry`）也一样。

### 屏幕位置不透明的外观能显示画面

- **macOS**：`DeviceSkin.openingScreen` 把外框图在屏幕范围内挖空，设备窗口和管理器里的预览都用它。（未提交）
- **Windows**：外框同样盖在画面上面（`DeviceView.cs` 里 `frameVisual` 在 `screenVisual` 之上）。所以外框图在屏幕位置不透明的外观，
  画面会被整个挡住。涉及电视全部外观、Pixel 2 到 Pixel 4 系列、Nexus 全系列、Pixel C、Wear OS 方形表。

### 外观裁掉四周空白，工具栏与设备间距固定

- **macOS**：所有模拟器外观加载后都会 `croppedToBody()`，只留 2 像素给抗锯齿边缘。标题栏和底部按钮离设备始终是 12 pt，
  不随窗口缩放。（未提交）
- **Windows**：只对折叠屏合上时的外观调用 `CroppedToBody()`。电视（四周空白最多，4K 外观上方有 86 像素）、Nexus、
  Pixel 2、Pixel C、Wear OS 等外观的空白会跟着窗口放大，把工具栏推远。

### 悬浮标题栏按内容定宽，出现在鼠标下方

macOS 上的做法（未提交）：

- 标题栏只有放下按钮和设备名称所需的宽度，不超过设备宽度。
- 比设备窄时，出现的那一刻以鼠标横坐标为中心，并且不超出设备左右边缘。
- 设备名称和按钮之间留 72 pt；设备窄时这段间距先缩到 8 pt，再隐藏名称。

Windows 上标题栏始终和设备一样宽（`FitTitleBar(device.Width)`）。

### 更多功能 › 网络

macOS 上的做法（未提交）：

- 开关：飞行模式（adb `cmd connectivity airplane-mode`），以及设备有才显示的 Wi‑Fi（`svc wifi`）、移动数据（`svc data`）。
- 以太网开关：Android 14 及以上、带以太网的设备才显示，用 `service call ethernet 13` 调用
  `IEthernetManager.setEthernetEnabled`，这是电视断网的唯一办法。
- 速度和延迟档位：通过模拟器控制台 `adb emu network speed` / `network delay` 设置，读取用 `network status`。
- 开关一按就立即切换，后台读取直到设备真正切换完成；设备没切过去才弹回。

代码在 `NetworkControls.swift`、`MorePanel.swift`。Windows 的 `Device/MorePanel.cs` 没有这一项。

### 电视遥控器

macOS 上的做法（未提交，`TvRemote.swift`）：

- 电视设备旁边有一个独立的遥控器小窗口：电源、方向键加确定、返回、主屏幕、设置、快退、播放暂停、快进、音量减、静音、音量加。
- 显示与否在悬浮标题栏里切换，是全局设置：关掉后，以后打开任何电视都不显示。
- 遥控器顶部的图钉切换“吸附”和“独立”，也是全局设置：
  - 吸附：贴在电视右侧，右侧放不下时换到左侧，拖动电视时实时换边；
  - 独立：可以拖到任意位置，不跟着电视移动。
- 确定（DPAD_CENTER）、设置、静音和三个媒体键，模拟器的 `sendKey` 发不出来，改走 `adb shell input keyevent`，松开时发送。
  确定如果发 ENTER，会提交电视软键盘所在的表单，而不是输入高亮的键。

Windows 上没有遥控器。

### 安装包里的开发环境检查

- **macOS**：DMG 里有 `检查开发环境.command`（`scripts/dmg/`）。它在终端里检查 SDK、emulator、adb、cmdline-tools、Java、
  AVD（标出处理器不匹配的）、已连接的手机和 SDK 转发器，并说明怎么补。
- **Windows**：MSI 没有对应的检查工具。

## Windows 已有，macOS 还没有

### 常驻图标和快速启动列表

- **Windows**：通知区域有应用图标，点击打开管理器；它的菜单列出全部 AVD 及其状态，选一个就显示、启动或连上它，也可以退出。
  任务栏按钮的跳转列表同样列出“模拟器管理器”和全部 AVD（`Core/TrayIcon.cs`、`Core/JumpList.cs`）。
- **macOS**：没有菜单栏图标，Dock 图标的右键菜单里也没有 AVD 列表。

### 不用鼠标的自测脚本

- **Windows**：调试版读取 `EMULATOR_SHELL_TEST_SCRIPT`（设备窗口）和 `EMULATOR_SHELL_MANAGER_SCRIPT`（管理器）。
  它们是 `;` 分隔的命令，如 `rotate right`、`fold`、`more`、`images`、`record device:<serial>`、`shot <name>`，
  用来在不操作鼠标的情况下检查窗口（`Device/DeviceSession.Debug.cs`、`Manager/ManagerWindow.Debug.cs`）。
- **macOS**：没有对应的机制。这几轮改动都没法在 macOS 上自动截图或点击验证，这项最值得补。

## 只在一个平台上需要的改动

下面这些只和一个平台有关，不算差距：

- `Task.pause(for:)` 和 `scripts/check-async-symbols.py`：绕开 Swift 编译器把 `Task.sleep(for:)` 的不同特化版本合并后出现的
  异步栈帧大小冲突。这是 Swift 和 grpc-swift 的问题，C# 没有。
- 编辑模拟器表单里“高级设置”的展开按钮和动画：修的是 SwiftUI `DisclosureGroup` 在分栏表单里的排版问题。
  Windows 的表单是另一套 WinUI 实现，有没有类似问题要单独看。
