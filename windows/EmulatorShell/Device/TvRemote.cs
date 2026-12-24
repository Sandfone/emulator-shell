using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace EmulatorShell;

/// How TV device windows show their remote, one setting for every TV: whether it shows (on until the user turns
/// it off) and whether it is docked to the TV (until the user frees it).
static class TvRemote
{
    private const string ShownKey = "showsTvRemote";
    private const string DockedKey = "docksTvRemote";

    /// Either setting changed, so every open TV window follows it.
    public static event Action? Changed;

    public static bool IsShown
    {
        get => Settings.GetBool(ShownKey, true);
        set
        {
            Settings.Set(ShownKey, value);
            Changed?.Invoke();
        }
    }

    /// Docked, the remote sits beside the TV, on its right unless the screen has no room there, and goes where
    /// the TV goes; free, it stays wherever it is dragged.
    public static bool IsDocked
    {
        get => Settings.GetBool(DockedKey, true);
        set
        {
            Settings.Set(DockedKey, value);
            Changed?.Invoke();
        }
    }

    /// OK: DPAD_CENTER, which has no W3C name ("Enter" sends ENTER, which on a TV's on-screen keyboard submits the
    /// form rather than typing the focused key), so it is sent by the input code the emulator's keyboard has for
    /// it. Sent down and up like the arrows, it can be held for a long press.
    public const string OkKey = "evdev:232";

    /// The Linux input code of `OkKey`, null for any other key.
    public static int? EvdevCode(string key) => key == OkKey ? 232 : null;

    /// A key the emulator's `SendKey` cannot send, named by its Android key code for `input keyevent`: the
    /// emulator knows "Settings", "AudioVolumeMute" and the media keys' names but sends nothing for them.
    public static string AdbKey(string code) => AdbPrefix + code;

    /// The Android key code of an `AdbKey`, null for a W3C name.
    public static string? AdbCode(string key) => key.StartsWith(AdbPrefix) ? key[AdbPrefix.Length..] : null;

    private const string AdbPrefix = "adb:";
}

/// A TV remote beside a TV's device window: a window of its own, so that, freed, it can be dragged anywhere. It
/// never takes the focus: the keyboard stays with the device. It is owned by the device window, so it stays
/// above it and is minimized with it.
sealed partial class TvRemoteWindow : Window
{
    /// A device key went down (`true`) or up; the key is a W3C key name, or a `TvRemote.AdbKey`.
    public event Action<string, bool>? Key;
    /// The dock button was clicked.
    public event Action? ToggleDock;
    /// Docked, dragging the remote drags the TV it belongs to.
    public event Action? DockedDrag;

    private const double Padding = 14;
    /// The strip above the keys holding the dock button and the grip, set apart from the keys.
    private const double Header = 26;
    private const double Button = 36;
    private const double Spacing = 10;
    private const double PadDiameter = 128;
    /// The remote's size in DIPs.
    public const double Width = Padding * 2 + Button * 3 + Spacing * 2 + 8;
    public const double Height = Header + Padding * 2 + Button + 16 + PadDiameter + 16 + Button * 3 + Spacing * 2;

    public nint Hwnd { get; }
    public bool IsDocked { get; private set; } = true;
    public bool IsShown => Native.IsWindowVisible(Hwnd);

    private readonly List<ToolbarButton> buttons = [];
    /// Each key's name, as Key reports it.
    private readonly Dictionary<ToolbarButton, string> keyNames = [];
    private readonly ToolbarButton dockButton = new("\uE718", "吸附在电视旁", null, 22, glyphSize: 11);
    private readonly DeviceWindow owner;

    public TvRemoteWindow(DeviceWindow owner)
    {
        this.owner = owner;
        Title = "遥控器";
        Hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.SetBorderAndTitleBar(false, false);
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
        }
        var style = Native.GetWindowLongPtr(Hwnd, Native.GWL_STYLE);
        Native.SetWindowLongPtr(Hwnd, Native.GWL_STYLE, (nint)(style & ~(Native.WS_BORDER | Native.WS_DLGFRAME | Native.WS_THICKFRAME)));
        // Not in the taskbar or Alt+Tab, and a click does not take the focus from the device window.
        var extended = Native.GetWindowLongPtr(Hwnd, Native.GWL_EXSTYLE);
        Native.SetWindowLongPtr(Hwnd, Native.GWL_EXSTYLE, (nint)((extended | Native.WS_EX_TOOLWINDOW | Native.WS_EX_NOACTIVATE) & ~Native.WS_EX_APPWINDOW));
        // Owned by the device window: above it, minimized and restored with it.
        Native.SetWindowLongPtr(Hwnd, GWLP_HWNDPARENT, owner.Hwnd);
        Native.SetWindowPos(Hwnd, 0, 0, 0, 0, 0, Native.SWP_NOMOVE | Native.SWP_NOSIZE | Native.SWP_NOZORDER | Native.SWP_NOACTIVATE | Native.SWP_FRAMECHANGED);
        TransparentWindow.Make(this, Hwnd);
        AppWindow.Closing += (_, e) => e.Cancel = true;

        var keys = new Canvas { Width = Width, Height = Height };
        Build(keys);
        var glass = new Border
        {
            Width = Width,
            Height = Height,
            CornerRadius = new CornerRadius(30),
            Background = ThemeResources.Brush("AcrylicInAppFillColorDefaultBrush"),
            BorderBrush = ThemeResources.Brush("SurfaceStrokeColorFlyoutBrush"),
            BorderThickness = new Thickness(1),
            Child = keys,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
        };
        // Dragging it, anywhere but on a key, moves it, or the TV while it is docked; the keys handle their own
        // presses, so those do not reach it.
        glass.PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(glass).Properties.IsLeftButtonPressed) return;
            e.Handled = true;
            if (IsDocked) DockedDrag?.Invoke(); else Drag();
        };
        Content = new Grid { Children = { glass } };
        SetDocked(true);
    }

    private const int GWLP_HWNDPARENT = -8;

    /// Shows the dock button's state: a pin while docked, a crossed-out one while free.
    public void SetDocked(bool docked)
    {
        IsDocked = docked;
        dockButton.Update(docked ? "\uE718" : "\uE77A", docked ? "已吸附在电视旁：点按改为独立放置" : "独立放置：点按吸附到电视旁", null);
    }

    /// Until the guest has booted the keys are disabled, like the title bar's.
    public void SetReady(bool ready)
    {
        foreach (var button in buttons) button.IsEnabledButton = ready;
    }

    public void Show() => AppWindow.Show(false);

    public void Hide() => AppWindow.Hide();

    /// Puts the remote beside `box` (a device window's box, in screen pixels): to its right, or to its left when
    /// the screen has no room on the right, centred on it vertically.
    public void Place(PixelRect box)
    {
        var screen = Screen.ForRect(box);
        var visible = screen.WorkArea;
        var scale = owner.Scale;
        double width = Math.Ceiling(Width * scale), height = Math.Ceiling(Height * scale), gap = Math.Round(16 * scale);
        var x = box.Right + gap;
        if (x + width > visible.Right && box.Left - gap - width >= visible.Left) x = box.Left - gap - width;
        x = Math.Min(x, visible.Right - width);
        var y = Math.Min(Math.Max(box.MidY - height / 2, visible.Top), visible.Bottom - height);
        MoveTo(Math.Round(x), Math.Round(y), width, height);
    }

    private void MoveTo(double x, double y, double width, double height) =>
        Native.SetWindowPos(Hwnd, 0, (int)x, (int)y, (int)width, (int)height,
                            Native.SWP_NOZORDER | Native.SWP_NOACTIVATE | Native.SWP_NOOWNERZORDER);

    // Dragging a free remote

    private Windows.Graphics.PointInt32 dragAnchor;
    private Native.RECT dragFrom;
    private bool dragging;

    /// Follows the pointer on every frame until the button comes up, as the device window does.
    private void Drag()
    {
        if (dragging || !Native.IsPrimaryButtonDown || !Native.GetWindowRect(Hwnd, out dragFrom)) return;
        dragging = true;
        dragAnchor = Native.CursorPosition;
        CompositionTarget.Rendering += StepDrag;
    }

    private void StepDrag(object? sender, object? e)
    {
        var pointer = Native.CursorPosition;
        MoveTo(dragFrom.Left + pointer.X - dragAnchor.X, dragFrom.Top + pointer.Y - dragAnchor.Y,
               dragFrom.Right - dragFrom.Left, dragFrom.Bottom - dragFrom.Top);
        if (Native.IsPrimaryButtonDown) return;
        CompositionTarget.Rendering -= StepDrag;
        dragging = false;
    }

    // Building

    /// From the top: power; the directional pad with OK in its middle; back, home and settings; the media keys;
    /// volume.
    private void Build(Canvas content)
    {
        // Above the keys and unlike them: a grip that says the remote can be dragged, and the dock button, small,
        // grey and without a round key's backing, in the corner.
        var grip = new Border { Width = 28, Height = 4, CornerRadius = new CornerRadius(2), Background = ThemeResources.Brush("TextFillColorTertiaryBrush") };
        Put(content, grip, (Width - 28) / 2, 8);
        dockButton.CornerRadius = new CornerRadius(6);
        dockButton.Tint = ThemeResources.Brush("TextFillColorSecondaryBrush");
        dockButton.Pressed += pressed => { if (!pressed) ToggleDock?.Invoke(); };
        Put(content, dockButton, Width - 18 - 22, 10);
        var top = Padding + Header;

        var power = KeyButton("\uE7E8", "电源", "Power");
        power.Tint = new SolidColorBrush(Color.FromArgb(255, 0xE5, 0x39, 0x35));
        Put(content, power, (Width - Button) / 2, top);
        top += Button + 16;

        var pad = new Border
        {
            Width = PadDiameter, Height = PadDiameter, CornerRadius = new CornerRadius(PadDiameter / 2),
            Background = ThemeResources.Brush("SubtleFillColorSecondaryBrush"),
        };
        Put(content, pad, (Width - PadDiameter) / 2, top);
        var reach = PadDiameter / 2 - Button / 2 - 4;
        double centreX = Width / 2, centreY = top + PadDiameter / 2;
        foreach (var (glyph, label, name, dx, dy) in new[]
        {
            ("\uE70E", "上", "ArrowUp", 0.0, -1.0), ("\uE70D", "下", "ArrowDown", 0, 1),
            ("\uE76B", "左", "ArrowLeft", -1, 0), ("\uE76C", "右", "ArrowRight", 1, 0),
        })
        {
            Put(content, KeyButton(glyph, label, name), centreX + dx * reach - Button / 2, centreY + dy * reach - Button / 2);
        }
        var ok = KeyButton("\uEA3B", "确定", TvRemote.OkKey, 44, glyphSize: 13);
        ok.CornerRadius = new CornerRadius(22);
        ok.BorderThickness = new Thickness(1);
        ok.BorderBrush = ThemeResources.Brush("ControlStrongStrokeColorDisabledBrush");
        Put(content, ok, centreX - 22, centreY - 22);
        top += PadDiameter + 16;

        (string Glyph, string Label, string Name)[][] rows =
        [
            [("\uE72B", "返回", "GoBack"), ("\uE80F", "主屏幕", "GoHome"), ("\uE713", "设置", TvRemote.AdbKey("SETTINGS"))],
            [("\uEB9E", "快退", TvRemote.AdbKey("MEDIA_REWIND")), ("\uE768", "播放 / 暂停", TvRemote.AdbKey("MEDIA_PLAY_PAUSE")),
             ("\uEB9D", "快进", TvRemote.AdbKey("MEDIA_FAST_FORWARD"))],
            [("\uE993", "音量 −", "AudioVolumeDown"), ("\uE74F", "静音", TvRemote.AdbKey("VOLUME_MUTE")), ("\uE995", "音量 +", "AudioVolumeUp")],
        ];
        const double rowWidth = Button * 3 + Spacing * 2;
        foreach (var row in rows)
        {
            for (var i = 0; i < row.Length; i++)
                Put(content, KeyButton(row[i].Glyph, row[i].Label, row[i].Name), (Width - rowWidth) / 2 + i * (Button + Spacing), top);
            top += Button + Spacing;
        }
    }

    private ToolbarButton KeyButton(string glyph, string label, string name, double size = Button, double glyphSize = 15)
    {
        var button = new ToolbarButton(glyph, label, null, size, glyphSize: glyphSize);
        button.CornerRadius = new CornerRadius(size / 2);
        button.Pressed += pressed => Key?.Invoke(name, pressed);
        buttons.Add(button);
        keyNames[button] = name;
        return button;
    }

    private static void Put(Canvas canvas, FrameworkElement element, double x, double y)
    {
        Canvas.SetLeft(element, Math.Round(x));
        Canvas.SetTop(element, Math.Round(y));
        canvas.Children.Add(element);
    }

#if DEBUG
    /// Presses the key named `label` ("确定", "上"…) and releases it `hold` milliseconds later, as a click would.
    public async void PressForTest(string label, int hold = 0)
    {
        var button = buttons.FirstOrDefault(b => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(b) == label);
        if (button == null) return;
        var name = keyNames[button];
        Key?.Invoke(name, true);
        if (hold > 0) await Task.Delay(hold);
        Key?.Invoke(name, false);
    }
#endif
}
