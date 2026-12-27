using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Input;
using System.Windows.Media;

namespace BiliListen.Windows;

public partial class SubtitleOverlay : Window
{
    private const int GwlExstyle = -20;
    private const int WsExTransparent = 0x00000020;
    private const int WsExToolWindow = 0x00000080;
    private const int WsExNoActivate = 0x08000000;
    private const int WmNcHitTest = 0x0084;
    private static readonly IntPtr HtClient = new(1);
    private static readonly IntPtr HtTransparent = new(-1);
    private static readonly Brush[] SubtitleColors =
    [
        Brushes.White,
        Brushes.Yellow,
        Brushes.Cyan
    ];
    private HwndSource? _source;
    private int _colorIndex;
    private bool _showBackground = true;

    public SubtitleOverlay()
    {
        InitializeComponent();
        PositionAtBottom();
    }

    public void SetSubtitle(string text)
    {
        SubtitleText.Text = text;
        if (!IsVisible)
            Show();
    }

    public void HideSubtitle() => Hide();

    public void AdjustSubtitleSize(double delta)
    {
        SubtitleText.FontSize = Math.Clamp(SubtitleText.FontSize + delta, 24, 64);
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
        Left = SystemParameters.WorkArea.Left + (SystemParameters.WorkArea.Width - Width) / 2;
        Top = SystemParameters.WorkArea.Bottom - Height - 48;
    }

    private void Window_SourceInitialized(object? sender, EventArgs e)
    {
        var handle = new WindowInteropHelper(this).Handle;
        var style = GetWindowLong(handle, GwlExstyle).ToInt64();
        SetWindowLong(handle, GwlExstyle, new IntPtr((style & ~WsExTransparent) | WsExToolWindow | WsExNoActivate));
        _source = HwndSource.FromHwnd(handle);
        _source.AddHook(WindowHook);
    }

    private IntPtr WindowHook(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message != WmNcHitTest)
            return IntPtr.Zero;

        var x = unchecked((short)(lParam.ToInt64() & 0xFFFF));
        var y = unchecked((short)((lParam.ToInt64() >> 16) & 0xFFFF));
        var point = PointFromScreen(new Point(x, y));
        var handleBounds = DragHandle.TransformToAncestor(this)
            .TransformBounds(new Rect(DragHandle.RenderSize));
        handled = true;
        return handleBounds.Contains(point) ? HtClient : HtTransparent;
    }

    private void DragHandle_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ButtonState == MouseButtonState.Pressed)
        {
            DragMove();
            e.Handled = true;
        }
    }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern IntPtr GetWindowLong(IntPtr window, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern IntPtr SetWindowLong(IntPtr window, int index, IntPtr value);
}
