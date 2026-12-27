using System.Text.Json;
using System.Windows;
using System.Windows.Input;
using Microsoft.Web.WebView2.Core;

namespace BiliListen.Windows;

public partial class MainWindow : Window
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly SubtitleOverlay _overlay = new();
    private bool _browserReady;
    private bool _muted = true;

    public MainWindow()
    {
        InitializeComponent();
    }

    private async void Window_Loaded(object sender, RoutedEventArgs e)
    {
        try
        {
            await Browser.EnsureCoreWebView2Async();
            Browser.CoreWebView2.WebMessageReceived += Browser_WebMessageReceived;
            Browser.CoreWebView2.FrameCreated += CoreWebView2_FrameCreated;
            Browser.CoreWebView2.NewWindowRequested += CoreWebView2_NewWindowRequested;
            Browser.CoreWebView2.NavigationStarting += CoreWebView2_NavigationStarting;
            await Browser.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(PlaybackBridge.Source);
            _browserReady = true;
            StatusText.Text = "浏览器已就绪。若视频有 B 站字幕，请在播放器中开启字幕。";
            NavigateTo(AddressBox.Text);
        }
        catch (Exception ex)
        {
            StatusText.Text = $"浏览器初始化失败：{ex.Message}。请安装或更新 Microsoft Edge WebView2 Runtime。";
        }
    }

    private void Browser_WebMessageReceived(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
        => HandlePlaybackMessage(e.WebMessageAsJson);

    private void CoreWebView2_FrameCreated(object? sender, CoreWebView2FrameCreatedEventArgs e)
    {
        AttachFrame(e.Frame);
    }

    private void AttachFrame(CoreWebView2Frame frame)
    {
        frame.WebMessageReceived += Frame_WebMessageReceived;
        frame.FrameCreated += CoreWebView2_FrameCreated;
    }

    private void Frame_WebMessageReceived(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
        => HandlePlaybackMessage(e.WebMessageAsJson);

    private void HandlePlaybackMessage(string message)
    {
        try
        {
            var state = JsonSerializer.Deserialize<PlaybackState>(message, JsonOptions);
            if (state is null || state.NoVideo)
                return;

            if (!string.IsNullOrWhiteSpace(state.Subtitle))
                _overlay.SetSubtitle(state.Subtitle);
            else
                _overlay.HideSubtitle();

            _muted = state.Muted;
            MuteButton.IsEnabled = !state.NoVideo;
            MuteButton.Content = _muted ? "开启声音" : "静音";

            if (state.NoVideo)
                StatusText.Text = $"等待视频播放：{state.Title}";
            else
                StatusText.Text = $"{(state.Paused ? "已暂停" : "正在播放")}  {state.Title}  {FormatTime(state.Time)} / {FormatTime(state.Duration)}";
        }
        catch (JsonException)
        {
            StatusText.Text = "无法读取网页播放器状态。";
        }
    }

    private void CoreWebView2_NewWindowRequested(object? sender, CoreWebView2NewWindowRequestedEventArgs e)
    {
        if (!Uri.TryCreate(e.Uri, UriKind.Absolute, out var uri) ||
            (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
            return;

        e.Handled = true;
        NavigateTo(uri.ToString());
    }

    private void CoreWebView2_NavigationStarting(object? sender, CoreWebView2NavigationStartingEventArgs e)
    {
        _overlay.HideSubtitle();
        AddressBox.Text = e.Uri;
    }

    private void NavigateButton_Click(object sender, RoutedEventArgs e) => NavigateTo(AddressBox.Text);

    private async void MuteButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_browserReady)
            return;

        try
        {
            var result = await Browser.CoreWebView2.ExecuteScriptAsync(
                "(() => { const videos = [...document.querySelectorAll('video')]; " +
                "const video = videos.find(v => !v.paused) || videos[0]; " +
                "if (!video) return null; video.muted = !video.muted; " +
                "if (!video.muted && video.volume === 0) video.volume = 0.5; " +
                "return video.muted; })()");
            if (bool.TryParse(result, out var muted))
            {
                _muted = muted;
                MuteButton.Content = _muted ? "开启声音" : "静音";
            }
        }
        catch (Exception ex)
        {
            StatusText.Text = $"切换声音失败：{ex.Message}";
        }
    }

    private void AddressBox_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
            NavigateTo(AddressBox.Text);
    }

    private void BackButton_Click(object sender, RoutedEventArgs e)
    {
        if (_browserReady && Browser.CoreWebView2.CanGoBack)
            Browser.CoreWebView2.GoBack();
    }

    private void ReloadButton_Click(object sender, RoutedEventArgs e)
    {
        if (_browserReady)
            Browser.CoreWebView2.Reload();
    }

    private void NavigateTo(string address)
    {
        if (!_browserReady)
            return;

        var candidate = address.Trim();
        if (!candidate.Contains("://", StringComparison.Ordinal))
            candidate = $"https://{candidate}";

        if (!Uri.TryCreate(candidate, UriKind.Absolute, out var uri) ||
            (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
        {
            StatusText.Text = "请输入有效的 HTTP 或 HTTPS 地址。";
            return;
        }

        AddressBox.Text = uri.ToString();
        Browser.CoreWebView2.Navigate(uri.ToString());
    }

    private static string FormatTime(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0)
            return "--:--";

        var time = TimeSpan.FromSeconds(seconds);
        return time.TotalHours >= 1 ? time.ToString(@"h\:mm\:ss") : time.ToString(@"m\:ss");
    }

    protected override void OnClosed(EventArgs e)
    {
        _overlay.Close();
        base.OnClosed(e);
    }

    private sealed class PlaybackState
    {
        public string Title { get; set; } = "";
        public string Subtitle { get; set; } = "";
        public double Time { get; set; }
        public double Duration { get; set; }
        public bool Paused { get; set; }
        public bool Muted { get; set; } = true;
        public bool NoVideo { get; set; }
    }
}
