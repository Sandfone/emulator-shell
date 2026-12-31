import CoreGraphics
import Foundation

/// The bash the app runs on a remote Linux host, and what its output means. Only bash, coreutils, procps and
/// iproute2 are needed there, which every desktop distribution has.
enum RemoteScripts {
    /// `text` as one word of a shell command.
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    /// Shared functions, and `$sdk`, the first folder with an emulator in it. adb would read the rest of the
    /// script from standard input, so everything run here gets none.
    private static func prelude(_ host: RemoteHost) -> String {
        """
        sdk=
        for d in \(quote(host.sdkPath ?? "")) "$ANDROID_HOME" "$ANDROID_SDK_ROOT" "$HOME/Android/Sdk" "$HOME/Android/sdk" "$HOME/android-sdk" /opt/android-sdk /usr/lib/android-sdk; do
          case "$d" in "~/"*) d="$HOME/${d#\\~/}";; esac
          if [ -n "$d" ] && [ -x "$d/emulator/emulator" ]; then sdk=$d; break; fi
        done
        avdhome=${ANDROID_AVD_HOME:-$HOME/.android/avd}
        state=$HOME/.cache/emulator-shell
        # The graphical session's X display, which the emulator needs to use the GPU even without a window.
        find_display() {
          local env number p
          env=$(systemctl --user show-environment 2>/dev/null)
          DISPLAY=$(printf '%s\\n' "$env" | sed -n 's/^DISPLAY=//p'); XAUTHORITY=$(printf '%s\\n' "$env" | sed -n 's/^XAUTHORITY=//p')
          number=${DISPLAY#:}; number=${number%%.*}
          if [ -z "$number" ] || [ ! -S "/tmp/.X11-unix/X$number" ]; then
            DISPLAY=
            for p in $(pgrep -u "$(id -u)" -f 'gnome-shell|plasmashell|xfce4-session|cinnamon-session|mate-session|lxqt-session|startplasma'); do
              env=$(tr '\\0' '\\n' < "/proc/$p/environ" 2>/dev/null)
              DISPLAY=$(printf '%s\\n' "$env" | sed -n 's/^DISPLAY=\\(:.*\\)/\\1/p'); XAUTHORITY=$(printf '%s\\n' "$env" | sed -n 's/^XAUTHORITY=//p')
              [ -n "$DISPLAY" ] && break
            done
          fi
          export DISPLAY XAUTHORITY
          [ -n "$XAUTHORITY" ] || unset XAUTHORITY
          [ -n "$DISPLAY" ]
        }
        # "pid avd" of each of this user's emulators, however it was started.
        emulators() {
          local p avd
          for p in $(pgrep -u "$(id -u)" -f '/qemu-system-[^ /]* '); do
            avd=$(tr '\\0' '\\n' < "/proc/$p/cmdline" 2>/dev/null | awk 'n{print;exit} /^-avd$/{n=1} /^@/{print substr($0,2);exit}')
            [ -n "$avd" ] && echo "$p $avd"
          done
        }

        """
    }

    // MARK: - State

    /// Everything the app shows about a host, in one round trip.
    static func poll(_ host: RemoteHost) -> String {
        prelude(host) + """
        echo "@host"
        echo "os=$(uname -s)"; echo "arch=$(uname -m)"; echo "sdk=$sdk"
        echo "distribution=$(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
        if [ ! -e /dev/kvm ]; then echo "kvm=missing"; elif [ -r /dev/kvm ] && [ -w /dev/kvm ]; then echo "kvm=ok"; else echo "kvm=denied"; fi
        find_display && echo "display=$DISPLAY"
        for f in "$avdhome"/*.ini; do
          [ -f "$f" ] || continue
          id=${f##*/}; id=${id%.ini}
          folder=$(sed -n 's/^path *= *//p' "$f"); [ -f "$folder/config.ini" ] || folder=$avdhome/$id.avd
          [ -f "$folder/config.ini" ] || continue
          echo "@avd"; echo "id=$id"
          grep -E '^(avd\\.ini\\.displayname|hw\\.lcd\\.(width|height)|image\\.sysdir\\.1|abi\\.type|hw\\.ramSize|tag\\.id) *=' "$folder/config.ini"
        done
        sockets=$(ss -ltnpH 2>/dev/null)
        list=$(emulators)
        while read -r p avd; do
          [ -n "$p" ] || continue
          echo "@run"; echo "id=$avd"; echo "pid=$p"
          # The emulator listens on an even port for its console and the next one for adb.
          echo "adb=$(printf '%s\\n' "$sockets" | grep "pid=$p," | grep -oE '127\\.0\\.0\\.1:55[5-9][0-9]|127\\.0\\.0\\.1:56[0-9][0-9]' | cut -d: -f2 | awk '$1%2==1' | sort -n | head -1)"
          if [ "$(cat "$state/$avd.pid" 2>/dev/null)" = "$p" ]; then
            grep -q 'Boot completed' "$state/$avd.log" && echo "booted=1" || echo "booted=0"
            grep -qE 'Could not start renderer|^PANIC' "$state/$avd.log" && echo "stuck=1"
          fi
        done <<< "$list"
        # One started here that is gone: why.
        for f in "$state"/*.pid; do
          [ -f "$f" ] || continue
          p=$(cat "$f"); kill -0 "$p" 2>/dev/null && continue
          avd=${f##*/}; avd=${avd%.pid}
          echo "@exit"; echo "id=$avd"
          # What ended it, or else the first error: those after it tend to follow from it.
          reason=$(grep -m1 -E '^(FATAL|PANIC)' "$state/$avd.log" 2>/dev/null)
          [ -n "$reason" ] || reason=$(grep -E '^ERROR' "$state/$avd.log" 2>/dev/null | grep -v 'adb daemon' | head -1)
          echo "error=$(printf '%s' "$reason" | sed 's/^[A-Z]* *[|:] *//' | cut -c1-300)"
          rm -f "$f"
        done
        exit 0

        """
    }

    struct Facts: Equatable {
        enum Kvm: String { case ok, denied, missing }
        var os = ""
        var arch = ""
        var distribution = ""
        var sdk: String?
        var kvm = Kvm.missing
        var display: String?
    }

    struct Running: Equatable {
        let pid: Int
        var adbPort: Int?
        var booted = true
        /// It failed to start but its process stays (the emulator hangs when it cannot use the GPU).
        var stuck = false
    }

    struct Report {
        var facts = Facts()
        var avds: [RemoteAvd] = []
        var running: [String: Running] = [:]
        /// The error of each emulator that ended since the last report, by AVD; empty when it left none.
        var exits: [String: String] = [:]
    }

    static func parse(_ output: String) throws -> Report {
        var report = Report()
        var seenHost = false
        // Whatever the login prints comes before the first section.
        for block in ("\n" + output).components(separatedBy: "\n@").dropFirst() {
            let lines = block.split(whereSeparator: \.isNewline)
            guard let kind = lines.first else { continue }
            var values: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let equals = line.firstIndex(of: "=") else { continue }
                values[line[..<equals].trimmingCharacters(in: .whitespaces)] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            }
            switch kind {
            case "host":
                seenHost = true
                report.facts = Facts(os: values["os"] ?? "", arch: values["arch"] ?? "", distribution: values["distribution"] ?? "",
                                     sdk: values["sdk"].flatMap { $0.isEmpty ? nil : $0 },
                                     kvm: values["kvm"].flatMap(Facts.Kvm.init) ?? .missing, display: values["display"])
            case "avd":
                guard let id = values["id"] else { continue }
                report.avds.append(RemoteAvd(id: id, config: values))
            case "run":
                guard let id = values["id"], let pid = values["pid"].flatMap(Int.init) else { continue }
                report.running[id] = Running(pid: pid, adbPort: values["adb"].flatMap(Int.init), booted: values["booted"] != "0",
                                             stuck: values["stuck"] == "1")
            case "exit":
                if let id = values["id"] { report.exits[id] = values["error"] ?? "" }
            default: break
            }
        }
        guard seenHost else { throw ShellError("主机没有返回预期的结果") }
        report.avds.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return report
    }

    // MARK: - Starting and stopping

    /// Starts an emulator that outlives this connection. Its snapshots are left alone: one made with other
    /// graphics can crash it, and a cold boot takes some 20 s.
    static func start(_ avd: String, sysdir: String?, on host: RemoteHost) -> String {
        prelude(host) + """
        avd=\(quote(avd))
        fail() { echo "$1" >&2; exit 1; }
        [ -n "$sdk" ] || fail "主机上没有找到 Android 模拟器"
        emulators | grep -qxE "[0-9]+ $(printf '%s' "$avd" | sed 's/[.]/\\\\./g')" && exit 0
        find_display || fail "主机上没有登录桌面，模拟器用不了显卡。先在主机上登录一次桌面再启动。"
        if command -v xdpyinfo >/dev/null && ! timeout 5 xdpyinfo >/dev/null 2>&1 </dev/null; then
          fail "主机的桌面（显示 $DISPLAY）没有响应。在主机上重新登录桌面后再启动。"
        fi
        mkdir -p "$state"
        # Sound comes from Android itself through the mirror, not from the host's speakers.
        setsid nohup "$sdk/emulator/emulator" -avd "$avd" -no-window -no-boot-anim -audio none -no-snapshot -gpu host \(EmulatorProcess.linuxArguments(sysdir: sysdir).joined(separator: " ")) > "$state/$avd.log" 2>&1 < /dev/null &
        echo $! > "$state/$avd.pid"
        exit 0

        """
    }

    /// Ends an emulator the way closing its window does; `force` is for one that does not react.
    static func stop(_ avd: String, force: Bool, on host: RemoteHost) -> String {
        prelude(host) + """
        avd=\(quote(avd))
        emulators | while read -r p name; do [ "$name" = "$avd" ] && kill -\(force ? "KILL" : "INT") "$p"; done
        exit 0

        """
    }

    // MARK: - "Allow USB debugging?"

    private static func device(_ adbPort: Int, on host: RemoteHost) -> String {
        prelude(host) + #"device() { timeout 10 "$sdk/platform-tools/adb" -s emulator-\#(adbPort - 1) "$@" </dev/null; }"# + "\n"
    }

    /// The host's own adb is trusted by the emulators it starts, so it can see the prompt meant for this Mac.
    static func readPrompt(adbPort: Int, on host: RemoteHost) -> String {
        device(adbPort, on: host) + """
        device shell input keyevent KEYCODE_WAKEUP; device shell wm dismiss-keyguard
        device shell uiautomator dump /data/local/tmp/es-ui.xml >/dev/null 2>&1
        device exec-out cat /data/local/tmp/es-ui.xml; device shell rm -f /data/local/tmp/es-ui.xml
        exit 0

        """
    }

    static func answer(_ prompt: DebuggingPrompt, adbPort: Int, on host: RemoteHost) -> String {
        let tap = { (point: CGPoint) in "device shell input tap \(Int(point.x)) \(Int(point.y))\nsleep 0.3\n" }
        return device(adbPort, on: host) + (prompt.always.map(tap) ?? "") + tap(prompt.allow) + "exit 0\n"
    }
}

/// An AVD on a remote host.
struct RemoteAvd: Identifiable, Hashable {
    let id: String
    let config: [String: String]

    var name: String {
        config["avd.ini.displayname"].flatMap { $0.isEmpty ? nil : $0 } ?? id.replacingOccurrences(of: "_", with: " ")
    }
    var resolution: String? {
        guard let width = config["hw.lcd.width"], let height = config["hw.lcd.height"] else { return nil }
        return "\(width) × \(height)"
    }
    var model: MirroredModel? {
        guard let type = config["hw.device.name"], let width = config["hw.lcd.width"].flatMap({ Int($0) }),
              let height = config["hw.lcd.height"].flatMap({ Int($0) }) else { return nil }
        return MirroredModel(type: type, width: width, height: height)
    }
    /// "API 35", from `system-images/android-35/google_apis_playstore/x86_64/`.
    var apiLabel: String? {
        config["image.sysdir.1"]?.split(separator: "/").first { $0.hasPrefix("android-") }.map { "API \($0.dropFirst("android-".count))" }
    }
    var abi: String? { config["abi.type"] }
    var memory: String? {
        config["hw.ramSize"].flatMap { Double($0.replacingOccurrences(of: "M", with: "")) }.map { String(format: "%.1f GB", $0 / 1024) }
    }
    var isLandscape: Bool {
        (config["hw.lcd.width"].flatMap(Int.init) ?? 0) > (config["hw.lcd.height"].flatMap(Int.init) ?? 0)
    }
}
