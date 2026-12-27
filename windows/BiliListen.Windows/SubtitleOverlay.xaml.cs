using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;

namespace BiliListen.Windows;

public partial class SubtitleOverlay : Window
{
    private const int GwlExstyle = -20;
    private const int WsExTransparent = 0x00000020;
    private const int WsExToolWindow = 0x00000080;
    private const int WsExNoActivate = 0x08000000;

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

    private void PositionAtBottom()
    {
        Left = SystemParameters.WorkArea.Left + (SystemParameters.WorkArea.Width - Width) / 2;
        Top = SystemParameters.WorkArea.Bottom - Height - 48;
    }

    private void Window_SourceInitialized(object? sender, EventArgs e)
    {
        var handle = new WindowInteropHelper(this).Handle;
        var style = GetWindowLong(handle, GwlExstyle).ToInt64();
        SetWindowLong(handle, GwlExstyle, new IntPtr(style | WsExTransparent | WsExToolWindow | WsExNoActivate));
    }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern IntPtr GetWindowLong(IntPtr window, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern IntPtr SetWindowLong(IntPtr window, int index, IntPtr value);
}
