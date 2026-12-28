using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;

namespace BiliListen.Windows;

public partial class SubtitleOverlay : Window
{
    private const int GwlExstyle = -20;
    private const int WsExTransparent = 0x00000020;
    private const int WsExToolWindow = 0x00000080;
    private const int WsExNoActivate = 0x08000000;
    private static readonly Brush[] SubtitleColors = [Brushes.White, Brushes.Yellow, Brushes.Cyan];
    private readonly SubtitleDragHandle _dragHandle;
    private readonly DispatcherTimer _hoverTimer;
    private int _colorIndex;
    private bool _showBackground = true;
    private bool _compact;

    public SubtitleOverlay()
    {
        InitializeComponent();
        PositionAtBottom();
        _dragHandle = new SubtitleDragHandle(this) { Topmost = true };
        _hoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        _hoverTimer.Tick += HoverTimer_Tick;
        _hoverTimer.Start();
    }

    public void SetSubtitle(string text)
    {
        SubtitleText.Text = text;
        if (text.Length > 0 || !string.IsNullOrWhiteSpace(TrackInfoText.Text))
            ShowIfNeeded();
    }

    public void SetTrackInfo(string text)
    {
        TrackInfoText.Text = text;
        TrackInfoText.Visibility = string.IsNullOrWhiteSpace(text) ? Visibility.Collapsed : Visibility.Visible;
        if (!string.IsNullOrWhiteSpace(text))
            ShowIfNeeded();
        else if (string.IsNullOrWhiteSpace(SubtitleText.Text))
            Hide();
    }

    public void HideSubtitle()
    {
        SubtitleText.Text = "";
        if (string.IsNullOrWhiteSpace(TrackInfoText.Text))
            Hide();
    }

    private void ShowIfNeeded()
    {
        if (IsVisible)
            return;
        Show();
        _dragHandle.Owner = this;
    }

    public void ToggleCompactMode()
    {
        _compact = !_compact;
        Width = _compact ? 440 : 1100;
        Height = _compact ? 112 : 140;
        CaptionBackground.MaxWidth = _compact ? 420 : 1020;
        SubtitleText.FontSize = _compact ? Math.Min(SubtitleText.FontSize, 28) : Math.Max(SubtitleText.FontSize, 36);
        TrackInfoText.Visibility = Visibility.Visible;
        PositionAtBottom();
        if (_dragHandle.IsVisible)
            _dragHandle.PositionBesideOverlay();
    }

    public void AdjustSubtitleSize(double delta)
    {
        var maximum = _compact ? 44 : 64;
        SubtitleText.FontSize = Math.Clamp(SubtitleText.FontSize + delta, 20, maximum);
    }

    public void CycleSubtitleColor()
    {
        _colorIndex = (_colorIndex + 1) % SubtitleColors.Length;
        SubtitleText.Foreground = SubtitleColors[_colorIndex];
    }

    public void ToggleSubtitleBackground()
    {
        _showBackground = !_showBackground;
        CaptionBackground.Background = _showBackground
            ? new SolidColorBrush(Color.FromArgb(201, 0, 0, 0))
            : Brushes.Transparent;
        CaptionBackground.Padding = _showBackground ? new Thickness(18, 8, 18, 8) : new Thickness(0);
    }

    private void PositionAtBottom()
    {
        var workArea = SystemParameters.WorkArea;
        if (_compact)
        {
            Left = workArea.Right - Width - 24;
            Top = workArea.Bottom - Height - 24;
        }
        else
        {
            Left = workArea.Left + (workArea.Width - Width) / 2;
            Top = workArea.Bottom - Height - 48;
        }
    }

    private void Window_SourceInitialized(object? sender, EventArgs e)
    {
        var handle = new WindowInteropHelper(this).Handle;
        var style = GetWindowLong(handle, GwlExstyle).ToInt64();
        var clickThrough = style | WsExTransparent | WsExToolWindow | WsExNoActivate;
        SetWindowLong(handle, GwlExstyle, new IntPtr(clickThrough));
    }

    private void HoverTimer_Tick(object? sender, EventArgs e)
    {
        if (!IsVisible || !GetCursorPos(out var cursor))
        {
            _dragHandle.Hide();
            return;
        }

        var topLeft = PointToScreen(new Point(0, 0));
        var bottomRight = PointToScreen(new Point(ActualWidth, ActualHeight));
        var overlayBounds = new Rect(topLeft, bottomRight);
        var cursorPoint = new Point(cursor.X, cursor.Y);
        var handleBounds = _dragHandle.IsVisible ? _dragHandle.GetScreenBounds() : Rect.Empty;

        if (overlayBounds.Contains(cursorPoint) || handleBounds.Contains(cursorPoint))
        {
            _dragHandle.PositionBesideOverlay();
            if (!_dragHandle.IsVisible)
                _dragHandle.Show();
        }
        else if (_dragHandle.IsVisible)
        {
            _dragHandle.Hide();
        }
    }

    protected override void OnClosed(EventArgs e)
    {
        _hoverTimer.Stop();
        _dragHandle.Close();
        base.OnClosed(e);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativePoint
    {
        public int X;
        public int Y;
    }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern IntPtr GetWindowLong(IntPtr window, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern IntPtr SetWindowLong(IntPtr window, int index, IntPtr value);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out NativePoint point);
}
