# Shipped in the installer, as the Start menu's 检查开发环境: checks what Emulator Shell needs, the same way the app
# looks for it (Core/Sdk.cs), and says how to install what is missing. The Windows twin of scripts/dmg/检查开发环境.command.
# Runs in Windows PowerShell 5, so this file keeps its byte order mark: without one, 5 reads it as the ANSI code page.
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$script:problems = 0

function Ok($text) { Write-Host '  ✓ ' -ForegroundColor Green -NoNewline; Write-Host $text }
function Bad($text, $hint) {
    Write-Host '  ✗ ' -ForegroundColor Red -NoNewline; Write-Host $text
    if ($hint) { Write-Host "    → $hint" -ForegroundColor DarkGray }
    $script:problems++
}
function Note($text, $hint) {
    Write-Host '  • ' -ForegroundColor Yellow -NoNewline; Write-Host $text
    if ($hint) { Write-Host "    → $hint" -ForegroundColor DarkGray }
}
function Section($title) { Write-Host; Write-Host $title -ForegroundColor White }
function Short($path) { $path -replace [regex]::Escape($env:USERPROFILE), '~' }
# The first line a tool prints, or null when it cannot run.
function FirstLine($exe, [string[]]$arguments) {
    # Java prints its version on stderr, which Windows PowerShell 5 turns into error records: take their text.
    try { (& $exe @arguments 2>&1 | ForEach-Object { "$_" } | Select-Object -First 1) } catch { $null }
}

$Host.UI.RawUI.WindowTitle = 'Emulator Shell · 开发环境检查'
Clear-Host
Write-Host 'Emulator Shell · 开发环境检查' -ForegroundColor Green

Section 'Emulator Shell'
$app = @((Join-Path $PSScriptRoot 'EmulatorShell.exe'), (Join-Path $env:LOCALAPPDATA 'Programs\Emulator Shell\EmulatorShell.exe'),
         (Join-Path $env:ProgramFiles 'Emulator Shell\EmulatorShell.exe')) | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($app) { Ok "已安装：$(Short $app)" } else { Bad '还没有安装' '运行 EmulatorShell-<版本>.msi' }

Section 'Android SDK'
$sdk = @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT) | Where-Object { $_ } | Select-Object -First 1
if (-not $sdk) { $sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk' }
$sdk = [Environment]::ExpandEnvironmentVariables($sdk) -replace '^~', $env:USERPROFILE
$adb = Join-Path $sdk 'platform-tools\adb.exe'
if (Test-Path $sdk) {
    Ok "SDK：$(Short $sdk)"
    $real = Join-Path $sdk 'emulator\emulator.real.exe'
    $emulator = if (Test-Path $real) { $real } else { Join-Path $sdk 'emulator\emulator.exe' }
    if (Test-Path $emulator) {
        Ok "模拟器：$((FirstLine $emulator '-version') -replace '^Android emulator version ', '')"
        if (Test-Path $real) { Ok 'Android Studio、Flutter 已经通过 Emulator Shell 打开模拟器' }
        else { Note '想让 Android Studio、Flutter 也用 Emulator Shell 打开模拟器？' '打开 app，管理器右上角 … › 让 Android Studio 等工具使用 Emulator Shell' }
        # Windows runs x86 images only with a hypervisor: Windows Hypervisor Platform, or the Android driver.
        $accel = (& $emulator -accel-check 2>&1 | Out-String)
        if ($accel -match '(?m)^0\s*$' -or $accel -match 'is installed and usable') {
            Ok "硬件加速：$((($accel -split "`n") | Where-Object { $_ -match 'usable|WHPX|AEHD' } | Select-Object -First 1).Trim())"
        } else {
            Bad '硬件加速不可用，模拟器会很慢或打不开' '在「启用或关闭 Windows 功能」里打开 Windows 虚拟机监控程序平台，并在 BIOS 里打开虚拟化'
        }
    } else {
        Bad '没有模拟器（emulator）' 'Android Studio › Settings › Android SDK › SDK Tools，勾选 Android Emulator'
    }
    if (Test-Path $adb) {
        Ok "adb：$((FirstLine $adb 'version') -replace '^Android Debug Bridge version ', '')"
    } else {
        Bad '没有 platform-tools（adb），连接手机需要它' 'app 的「物理设备」页可以一键安装，或在 SDK Tools 里勾选 Android SDK Platform-Tools'
    }
    $tools = Get-ChildItem (Join-Path $sdk 'cmdline-tools') -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'bin\avdmanager.bat') }
    if ($tools) { Ok "命令行工具（avdmanager、sdkmanager）：$(($tools.Name | Sort-Object) -join '、')" }
    else { Bad '没有 cmdline-tools，新建设备和下载系统镜像需要它' 'SDK Tools 里勾选 Android SDK Command-line Tools (latest)' }
} else {
    Bad "找不到 Android SDK（$(Short $sdk)）" '安装 Android Studio（https://developer.android.com/studio），或设置 ANDROID_HOME'
}

Section 'Java（新建设备、下载镜像时用）'
# As the app picks it: JAVA_HOME unless it is older than 17, else Android Studio's own runtime.
function OldJava($home_) {
    $release = Join-Path $home_ 'release'
    (Test-Path $release) -and ((Get-Content $release -Raw) -match 'JAVA_VERSION="(1\.|11)')
}
$java = $null
if ($env:JAVA_HOME -and (Test-Path (Join-Path $env:JAVA_HOME 'bin\java.exe')) -and -not (OldJava $env:JAVA_HOME)) { $java = $env:JAVA_HOME }
if (-not $java) {
    $java = @((Join-Path $env:LOCALAPPDATA 'Programs\Android Studio\jbr'), (Join-Path $env:ProgramFiles 'Android\Android Studio\jbr'),
              (Join-Path $env:LOCALAPPDATA 'Programs\Android Studio Preview\jbr')) |
        Where-Object { Test-Path (Join-Path $_ 'bin\java.exe') } | Select-Object -First 1
}
if ($java) { Ok "$(FirstLine (Join-Path $java 'bin\java.exe') '-version')  ($(Short $java))" }
else { Bad '找不到 Java 17 或更新的版本' '装了 Android Studio 就自带；或者安装 JDK 17 并设置 JAVA_HOME' }

Section '虚拟设备（AVD）'
$avdHome = if ($env:ANDROID_AVD_HOME) { $env:ANDROID_AVD_HOME }
           elseif ($env:ANDROID_USER_HOME) { Join-Path $env:ANDROID_USER_HOME 'avd' }
           else { Join-Path $env:USERPROFILE '.android\avd' }
$mine = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x86' }
$count = 0
foreach ($ini in Get-ChildItem $avdHome -Filter *.ini -ErrorAction SilentlyContinue) {
    $name = $ini.BaseName
    $folder = (Select-String -Path $ini.FullName -Pattern '^path=(.*)' | Select-Object -First 1).Matches.Groups[1].Value
    if (-not $folder -or -not (Test-Path $folder)) { $folder = Join-Path $avdHome "$name.avd" }
    $abi = (Select-String -Path (Join-Path $folder 'config.ini') -Pattern '^abi\.type\s*=\s*(.*)' -ErrorAction SilentlyContinue |
        Select-Object -First 1).Matches.Groups[1].Value
    $count++
    if ($abi -and -not $abi.StartsWith($mine)) { Bad "$name（$abi）是别的处理器的镜像，这台电脑跑不了" "在 app 里新建一台 $mine 的设备" }
    else { Ok "$name  $(if ($abi) { $abi } else { '未知镜像' })" }
}
if ($count -eq 0) { Note '还没有虚拟设备' '打开 app，点左下角「+」新建一台' }

Section '连接的手机和平板'
if (Test-Path $adb) {
    $lines = & $adb devices -l 2>$null | Select-Object -Skip 1 | Where-Object { $_ -and $_ -notmatch '^emulator-' -and $_ -notmatch '^\*' }
    if (-not $lines) { Note '现在没有连着的手机' '用 USB 连上并打开 USB 调试，或在 app 里用 Wi‑Fi 配对' }
    foreach ($line in $lines) {
        $serial = ($line -split '\s+')[0]
        $model = if ($line -match 'model:(\S+)') { $Matches[1] -replace '_', ' ' } else { $serial }
        if ($line -match '\sunauthorized') { Note "$serial 等待授权" '在手机上点「允许 USB 调试」' }
        elseif ($line -match '\soffline') { Note "$serial 离线" '拔掉重插，或在手机上撤销 USB 调试授权后重连' }
        else { Ok "$model  $serial · 可以投屏、截图、录屏" }
    }
} else {
    Note '需要 adb 才能看到手机'
}

Write-Host
if ($script:problems -eq 0) { Write-Host '一切就绪。' -ForegroundColor Green }
else { Write-Host "有 $script:problems 项需要处理，按上面的提示装好后再运行一次。" }
Write-Host
if ($app) {
    Write-Host '按 回车 打开 Emulator Shell，其他键退出 ' -NoNewline
    try { if ([Console]::ReadKey($true).Key -eq 'Enter') { Start-Process $app } } catch { }
} else {
    Write-Host '按任意键退出 ' -NoNewline
    try { [Console]::ReadKey($true) | Out-Null } catch { }
}
