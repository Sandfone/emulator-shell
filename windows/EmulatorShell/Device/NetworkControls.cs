namespace EmulatorShell;

/// The device's network as the "More" panel shows it: the guest's own switches, read and changed over adb,
/// and the speed and latency the emulator imposes on its link, through its console (`adb emu network …`).
/// The gRPC API has no network calls.
sealed record NetworkStatus
{
    /// Speed and latency profiles of the emulator console, with what each sets (bits/s down and up, ms
    /// minimum and maximum latency), for reading the current one back from `network status`.
    public sealed record Profile(string Id, string Name, string Detail, int[] Values)
    {
        public string MenuLabel => Detail.Length == 0 || Id == "full" ? Name : $"{Name}（{Detail}）";
    }

    public static readonly Profile[] Speeds =
    [
        new("full", "不限速", "以电脑的网络速度", [0, 0]),
        new("lte", "4G LTE", "下行 173 Mbps · 上行 58 Mbps", [173_000_000, 58_000_000]),
        new("hsdpa", "3G HSDPA", "下行 14 Mbps · 上行 5.8 Mbps", [13_980_000, 5_760_000]),
        new("umts", "3G UMTS", "384 kbps", [384_000, 384_000]),
        new("edge", "2G EDGE", "474 kbps", [473_600, 473_600]),
        new("gprs", "2G GPRS", "下行 57.6 kbps · 上行 28.8 kbps", [57_600, 28_800]),
        new("gsm", "GSM", "14.4 kbps", [14_400, 14_400]),
    ];

    public static readonly Profile[] Delays =
    [
        new("none", "无延迟", "", [0, 0]),
        new("umts", "3G", "35–200 ms", [35, 200]),
        new("edge", "EDGE", "80–400 ms", [80, 400]),
        new("gsm", "GSM", "150–550 ms", [150, 550]),
    ];

    public bool Airplane { get; init; }
    /// Null when the device has no Wi‑Fi (or no telephony, for mobile data; or no Ethernet, or an Android
    /// before 14, for Ethernet).
    public bool? Wifi { get; init; }
    public bool? MobileData { get; init; }
    /// Whether the device has an Ethernet network. Android has no command for it, but its Ethernet service
    /// can be told to turn Ethernet off, the one way to take a device on Ethernet (a TV) offline.
    public bool? Ethernet { get; init; }
    /// What the device's default network goes over ("以太网", "Wi‑Fi", "移动网络", "已联网"); null when it has none.
    public string? Transport { get; init; }
    /// A profile id from `Speeds` / `Delays`, or null for values none of them sets.
    public string? Speed { get; init; } = "full";
    public string? Delay { get; init; } = "none";
    public bool Loaded { get; init; }

    public const string EthernetTransport = "以太网";

    public string Summary
    {
        get
        {
            if (!Loaded) return "…";
            if (Airplane) return "飞行模式";
            if (Transport == null) return "未连接";
            if (Speed == "full") return Transport;
            return Speeds.FirstOrDefault(p => p.Id == Speed)?.Name ?? "限速";
        }
    }

    /// Reads the switches and the default network in one shell round trip, and the link's profiles from the
    /// emulator's console.
    public static async Task<NetworkStatus> Read(string serial)
    {
        string[] script =
        [
            "echo airplane=$(cmd connectivity airplane-mode)",
            "echo hasWifi=$(pm has-feature android.hardware.wifi)",
            "echo wifi=$(cmd wifi status 2>/dev/null | head -n 1)",
            "echo hasPhone=$(pm has-feature android.hardware.telephony)",
            "echo data=$(settings get global mobile_data)",
            // `ni{TYPE` in the NetworkAgentInfo of the default network ("Active default network: N") names
            // what it goes over.
            "d=$(dumpsys connectivity 2>/dev/null)",
            "n=$(echo \"$d\" | grep 'Active default network' | head -n 1 | grep -o '[0-9]*$')",
            "echo transport=$(echo \"$d\" | grep \"NetworkAgentInfo{network{$n}\" | grep -o 'ni{[A-Za-z_]*' | head -n 1)",
            "echo hasEthernet=$(pm has-feature android.hardware.ethernet)",
            "echo sdk=$(getprop ro.build.version.sdk)",
            "echo ethernet=$(echo \"$d\" | grep -c 'ni{Ethernet')",
        ];
        var output = await Adb.Shell(string.Join("; ", script), serial, TimeSpan.FromSeconds(15));
        var values = new Dictionary<string, string>();
        foreach (var line in output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var parts = line.Split('=', 2);
            values[parts[0]] = parts.Length > 1 ? parts[1].Trim() : "";
        }
        string? Value(string key) => values.GetValueOrDefault(key);

        bool? ethernet = null;
        if (Value("hasEthernet") == "true" && int.TryParse(Value("sdk"), out var sdk) && sdk >= 34)
            ethernet = int.TryParse(Value("ethernet"), out var count) && count > 0;
        var type = Value("transport") is { Length: > 3 } transport ? transport[3..].ToUpperInvariant() : "";

        var console = await Console(["network", "status"], serial);
        int[] Numbers(string label) => console.Split('\n')
            .Where(line => line.Contains(label))
            .Select(line => line.Split(':').Last().Trim().Split(' ')[0])
            .Select(text => int.TryParse(text, out var number) ? (int?)number : null)
            .OfType<int>().ToArray();
        int[] speed = Numbers("speed"), latency = Numbers("latency");

        return new NetworkStatus
        {
            Airplane = Value("airplane") == "enabled",
            Wifi = Value("hasWifi") == "true" ? Value("wifi")?.Contains("enabled") == true : null,
            MobileData = Value("hasPhone") == "true" ? Value("data") == "1" : null,
            Ethernet = ethernet,
            Transport = type switch
            {
                "ETHERNET" => EthernetTransport,
                "WIFI" => "Wi‑Fi",
                "MOBILE" => "移动网络",
                "" => null,
                _ => "已联网",
            },
            Speed = Speeds.FirstOrDefault(p => p.Values.SequenceEqual(speed))?.Id,
            Delay = Delays.FirstOrDefault(p => p.Values.SequenceEqual(latency))?.Id,
            Loaded = true,
        };
    }

    /// A command to the emulator's console; adb signs in with the console's auth token.
    public static async Task<string> Console(string[] arguments, string serial)
    {
        var output = await Adb.Text(["emu", .. arguments], serial, TimeSpan.FromSeconds(15));
        if (output.Split('\n').FirstOrDefault(line => line.StartsWith("KO")) is { } failure)
            throw new ShellException($"模拟器拒绝了“{string.Join(" ", arguments)}”：{failure[2..].Trim()}");
        return output;
    }
}

sealed partial class DeviceControls
{
    public NetworkStatus Network { get; private set; } = new();
    /// The device's adb serial, once adb lists it; the network controls go through adb.
    public Func<string?> Serial { get; set; } = () => null;

    public async Task RefreshNetwork()
    {
        if (await Task.Run(Serial) is not { } serial) return;
        try
        {
            Network = await NetworkStatus.Read(serial);
            Notify();
        }
        catch (Exception error)
        {
            Log.Error($"{DeviceName}: reading the network: {error.Message}");
        }
    }

    public Task SetAirplaneMode(bool on) =>
        ChangeNetwork(on ? "已打开飞行模式。" : "已关闭飞行模式。", n => n with { Airplane = on }, n => n.Airplane == on,
                      serial => Adb.Shell($"cmd connectivity airplane-mode {(on ? "enable" : "disable")}", serial));

    public Task SetWifi(bool on) =>
        ChangeNetwork(on ? "已打开 Wi‑Fi。" : "已关闭 Wi‑Fi。", n => n with { Wifi = on }, n => n.Wifi == on,
                      serial => Adb.Shell($"svc wifi {(on ? "enable" : "disable")}", serial));

    public Task SetMobileData(bool on) =>
        ChangeNetwork(on ? "已打开移动数据。" : "已关闭移动数据。", n => n with { MobileData = on }, n => n.MobileData == on,
                      serial => Adb.Shell($"svc data {(on ? "enable" : "disable")}", serial));

    /// `IEthernetManager.setEthernetEnabled`, transaction 13 from Android 14 on; the shell holds the
    /// NETWORK_SETTINGS permission it needs.
    public Task SetEthernet(bool on) =>
        ChangeNetwork(on ? "已打开以太网。" : "已关闭以太网，设备断网了。", n => n with { Ethernet = on }, n => n.Ethernet == on, async serial =>
        {
            var reply = await Adb.Shell($"service call ethernet 13 i32 {(on ? 1 : 0)}", serial);
            if (!reply.Contains("Result: Parcel(") || reply.Contains("Exception"))
                throw new ShellException($"设备拒绝切换以太网：{reply.Trim()}");
            return reply;
        });

    public Task SetNetworkSpeed(string id)
    {
        var name = NetworkStatus.Speeds.FirstOrDefault(p => p.Id == id)?.Name ?? id;
        return ChangeNetwork($"网络速度已设为{name}。", n => n with { Speed = id }, null,
                             serial => NetworkStatus.Console(["network", "speed", id], serial));
    }

    public Task SetNetworkDelay(string id)
    {
        var name = NetworkStatus.Delays.FirstOrDefault(p => p.Id == id)?.Name ?? id;
        return ChangeNetwork($"网络延迟已设为{name}。", n => n with { Delay = id }, null,
                             serial => NetworkStatus.Console(["network", "delay", id], serial));
    }

    /// Shows the change at once (`show`), runs it with the device's serial, then reads the network back.
    /// A switch takes the guest a moment, up to seconds for Ethernet, so the reading is repeated until it
    /// agrees with `settled`; meanwhile the switch stays where it was put, and only goes back if the device
    /// never gets there.
    private async Task ChangeNetwork(string success, Func<NetworkStatus, NetworkStatus> show, Func<NetworkStatus, bool>? settled,
                                     Func<string, Task<string>> change)
    {
        if (await Task.Run(Serial) is not { } serial)
        {
            Status = new Message("还连不上设备的 adb，稍后再试。", true);
            Notify();
            return;
        }
        var before = Network;
        Network = show(Network);
        Status = null;
        Notify();
        try
        {
            await change(serial);
        }
        catch (Exception error)
        {
            Network = before;
            Log.Error($"{DeviceName}: {error.Message}");
            Status = new Message(error is ShellException ? error.Message : $"操作失败：{error.Message}", true);
            Notify();
            return;
        }
        if (settled == null)
        {
            Status = new Message(success, false);
            await RefreshNetwork();
            return;
        }
        for (var i = 0; i < 20; i++)
        {
            try
            {
                var read = await NetworkStatus.Read(serial);
                if (settled(read))
                {
                    Network = read;
                    Status = new Message(success, false);
                    Notify();
                    return;
                }
            }
            catch { }
            await Task.Delay(500);
        }
        await RefreshNetwork();
        Status = new Message("设备没有完成切换。", true);
        Notify();
    }
}
