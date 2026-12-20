using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI.ViewManagement;

namespace EmulatorShell;

/// The system's theme brushes for elements made in code. A brush read from `Application.Current.Resources` is
/// the one for the theme of that moment and stays so, while text and icons, styled by XAML, follow the system
/// when it switches between light and dark (at sunset, say): the bars stayed white under icons turned white.
/// The brushes given here, one for each key, take the new theme's colours when it changes.
static class ThemeResources
{
    private static readonly UISettings Settings = new();
    private static readonly Dictionary<string, Brush> Brushes = [];
    private static DispatcherQueueTimer? later;

    /// Called on the UI thread.
    public static Brush Brush(string key)
    {
        if (Brushes.TryGetValue(key, out var known)) return known;
        var source = (Brush)Application.Current.Resources[key];
        Brush? copy = source switch
        {
            SolidColorBrush => new SolidColorBrush(),
            AcrylicBrush => new AcrylicBrush(),
            _ => null,
        };
        // A kind that is not copied is given as it is, and does not follow the theme.
        if (copy == null) return source;
        Set(copy, source);
        if (later == null)
        {
            var queue = DispatcherQueue.GetForCurrentThread();
            later = queue.CreateTimer();
            later.Interval = TimeSpan.FromMilliseconds(400);
            later.IsRepeating = false;
            later.Tick += (_, _) => Refresh();
            // Raised on another thread, and possibly before the app has taken the new theme: hence once more, later.
            Settings.ColorValuesChanged += (_, _) => queue.TryEnqueue(() =>
            {
                Refresh();
                later.Start();
            });
        }
        Brushes[key] = copy;
        return copy;
    }

    private static void Refresh()
    {
        foreach (var (key, brush) in Brushes)
        {
            if (Application.Current.Resources.TryGetValue(key, out var value) && value is Brush source) Set(brush, source);
        }
        Log.Debug($"theme brushes set again: {Brushes.Count}");
    }

    private static void Set(Brush brush, Brush source)
    {
        brush.Opacity = source.Opacity;
        switch (brush, source)
        {
            case (SolidColorBrush solid, SolidColorBrush from):
                solid.Color = from.Color;
                break;
            case (AcrylicBrush acrylic, AcrylicBrush from):
                acrylic.TintColor = from.TintColor;
                acrylic.TintOpacity = from.TintOpacity;
                acrylic.TintLuminosityOpacity = from.TintLuminosityOpacity;
                acrylic.FallbackColor = from.FallbackColor;
                acrylic.AlwaysUseFallback = from.AlwaysUseFallback;
                break;
        }
    }
}
