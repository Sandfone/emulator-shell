# 两个平台的功能差距

记录在一个平台上已经做好、另一个平台还没做的功能，方便排期补齐。每补齐一项，就把它从这里删掉。

两边实现方式不同但功能对等的地方（帧传输、声音、关机、菜单位置等），在 README 的
[Differences from macOS](../README.md#differences-from-macos) 里说明，这里不重复。

对照的是 2026-12-20 的代码。

## macOS 已有，Windows 还没有

目前没有。

## Windows 已有，macOS 还没有

### 常驻图标和快速启动列表

- **Windows**：通知区域有应用图标，点击打开管理器；它的菜单列出全部 AVD 及其状态，选一个就显示、启动或连上它，也可以退出。
  任务栏按钮的跳转列表同样列出“模拟器管理器”和全部 AVD（`Core/TrayIcon.cs`、`Core/JumpList.cs`）。
- **macOS**：没有菜单栏图标，Dock 图标的右键菜单里也没有 AVD 列表。

### 遥控器“确定”键长按

- **Windows**：“确定”用输入码 232（模拟器键盘上的 `DPAD_CENTER`）经 gRPC 分别发送按下和松开，按住就是长按
  （`Device/TvRemote.cs` 的 `OkKey`、`EmulatorClient.SendKeyCode`）。
- **macOS**：仍在松开时用 `adb shell input keyevent` 发一次，按多久都是短按（`TvRemote.swift`、`DeviceSession.swift` 的 `sendKey`）。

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
  Windows 的表单用 WinUI 的 `Expander`，本来就是整行宽的按钮、向下滑开，没有这个问题。
