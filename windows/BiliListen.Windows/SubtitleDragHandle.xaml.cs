using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;

namespace BiliListen.Windows;

public partial class SubtitleDragHandle : Window
{
    private readonly SubtitleOverlay _overlay;

    public SubtitleDragHandle(SubtitleOverlay overlay)
    {
        InitializeComponent();
        _overlay = overlay;
    }

    public void PositionBesideOverlay()
    {
        Left = _overlay.Left + _overlay.Width - Width - 12;
        Top = _overlay.Top + (_overlay.Height - Height) / 2;
    }

    public Rect GetScreenBounds()
    {
        var topLeft = PointToScreen(new Point(0, 0));
        var bottomRight = PointToScreen(new Point(ActualWidth, ActualHeight));
        return new Rect(topLeft, bottomRight);
    }

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        var handle = new WindowInteropHelper(this).Handle;
        var style = GetWindowLong(handle, -20).ToInt64();
        SetWindowLong(handle, -20, new IntPtr(style | 0x00000080 | 0x08000000));
    }

    private void Window_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ButtonState != MouseButtonState.Pressed)
            return;

        var startLeft = Left;
        var startTop = Top;
        DragMove();
        _overlay.Left += Left - startLeft;
        _overlay.Top += Top - startTop;
        PositionBesideOverlay();
        e.Handled = true;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern IntPtr GetWindowLong(IntPtr window, int index);

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern IntPtr SetWindowLong(IntPtr window, int index, IntPtr value);
}
