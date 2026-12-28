# 两个平台的功能差距

记录在一个平台上已经做好、另一个平台还没做的功能，方便排期补齐。每补齐一项，就把它从这里删掉。

两边实现方式不同但功能对等的地方（帧传输、声音、关机、菜单位置等），在 README 的
[Differences from macOS](../README.md#differences-from-macos) 里说明，这里不重复。

对照的是 2026-12-20 的代码。

## macOS 已有，Windows 还没有

### 没有 SDK 时的引导、应用内下载 SDK、切换 SDK

macOS 上的做法（`SdkOnboardingViews.swift`、`SdkInstaller.swift`、`SdkEnvironment.swift`）：

- 没有 SDK 时，管理器详情区显示引导页，工具栏的“Wi-Fi 配对”“系统镜像”“+”不可用。
- 先检测 Java（17 及以上）：没有或版本太低时提示安装（可复制的 brew 命令、Adoptium 链接、选择 Java 位置），
  在此之前不能下载 SDK，但可以选择磁盘上已有的 SDK 文件夹。
- 有 Java 时，“下载并安装”直接从 Google 的 `repository2-3.xml` 下载命令行工具、模拟器、平台工具到 `~/Library/Android/sdk`：
  显示进度和速度，SHA-1 校验，写 `package.xml`，可取消，失败可重试（只下载没装好的）。装完自动切到设备列表。
- “Android SDK…”（⌘,）面板列出找到的所有 SDK（正在使用的、默认位置、`ANDROID_HOME`、Homebrew、手动添加的），
  显示各组件版本或缺少的部分，可以切换；选择存在 `sdkPath`，Java 选择存在 `javaHome`。

Windows 上只认 `%ANDROID_HOME%`、`%ANDROID_SDK_ROOT%` 和 `%LOCALAPPDATA%\Android\Sdk`，没有 SDK 时没有引导，也不能在应用内下载或切换 SDK。

### 点应用图标先回到设备窗口

- **macOS**：点 Dock 图标只把设备窗口拉到前面（全部最小化时还原），管理器留在原处、不跟着出来；没有设备窗口时才打开管理器。
  管理器从“窗口 › 设备管理器”（⇧⌘2）或 Dock 图标右键菜单的“设备管理器”打开（`AppDelegate.applicationShouldHandleReopen`）。
- **Windows**：点通知区域图标总是打开管理器，有设备窗口开着也一样（`App.xaml.cs` 里 `tray.Clicked += ShowManager`）。
  要对齐的话，可以改成有设备窗口时把它们拉到前面，管理器只从图标菜单和跳转列表的“模拟器管理器”打开。

### 模拟器录屏

macOS 上的做法（`ScreenRecorder.swift` 里的 `EmulatorRecorder`，`DeviceSession.swift` 的“Recording”一节）：

- 模拟器窗口的悬浮标题栏有“录屏”按钮（电视也有），⇧⌘R 和右键菜单也能开始、停止；录制中按钮变红，标题栏隐藏时设备上方显示时长，
  存到桌面 `<avd>_<date>.mp4`，点提示在访达中显示。
- 不另开帧流：直接用窗口已经在收的帧，到达时拷出来交给物理设备也在用的录制器（H.264 + AAC 的 MP4），尺寸等于窗口显示的像素。
  转动、折叠后加黑边放进第一帧的尺寸；折叠动画期间停在最后一帧，跳过刚点亮的屏幕送来的花屏帧。
- 声音用 App 自己播放的 `streamAudio` 包。模拟器只在设备有声音时发包，录制器（两种设备共用）把包首尾相接，没有包的时段补静音。

Windows 的 `DeviceChrome.cs` 只给物理设备放录屏按钮，模拟器窗口不能录屏。

## Windows 已有，macOS 还没有

### 常驻图标和快速启动列表

- **Windows**：通知区域有应用图标，点击打开管理器；它的菜单列出全部 AVD 及其状态，选一个就显示、启动或连上它，也可以退出。
  任务栏按钮的跳转列表同样列出“模拟器管理器”和全部 AVD（`Core/TrayIcon.cs`、`Core/JumpList.cs`）。
- **macOS**：没有菜单栏图标；Dock 图标的右键菜单里只有“设备管理器”，没有 AVD 列表。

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
