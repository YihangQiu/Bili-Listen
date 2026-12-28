using System.Text.Json;
using System.Text.RegularExpressions;
using System.Net.Http;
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
    private readonly SongLyricsService _lyricsService = new();
    private readonly HashSet<CoreWebView2Frame> _playerFrames = [];
    private bool _browserReady;
    private bool _muted = true;
    private string _activeTrackKey = "";
    private string _lyricStatus = "";
    private IReadOnlyList<TimedLyric> _lyrics = [];
    private IReadOnlyList<LyricMatch> _lyricCandidates = [];
    private LyricMatch? _selectedLyricMatch;
    private CancellationTokenSource? _lyricsSearchCancellation;
    private PlaybackState? _latestState;
    private string _overlayTrackInfo = "";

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
            StatusText.Text = "浏览器已就绪。有可用字幕时会自动开启。";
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
        _playerFrames.Add(frame);
        frame.WebMessageReceived += Frame_WebMessageReceived;
        frame.FrameCreated += CoreWebView2_FrameCreated;
        frame.Destroyed += (_, _) => _playerFrames.Remove(frame);
    }

    private void Frame_WebMessageReceived(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
        => HandlePlaybackMessage(e.WebMessageAsJson);

    private void HandlePlaybackMessage(string message)
    {
        try
        {
            var state = JsonSerializer.Deserialize<PlaybackState>(message, JsonOptions);
            if (state is null)
                return;
            if (state.NoVideo && _latestState is not null)
                return;

            _muted = state.Muted;
            MuteButton.IsEnabled = !state.NoVideo;
            if (!state.NoVideo)
                MuteButton.Content = _muted ? "开启声音" : "静音";

            if (state.NoVideo)
            {
                _overlay.HideSubtitle();
                _latestState = null;
                _activeTrackKey = "";
                _lyrics = [];
                _lyricCandidates = [];
                _selectedLyricMatch = null;
                CandidateSelectButton.Visibility = Visibility.Collapsed;
                _lyricStatus = "";
                _overlayTrackInfo = "";
                _overlay.SetTrackInfo("");
                _lyricsSearchCancellation?.Cancel();
                _lyricsSearchCancellation?.Dispose();
                _lyricsSearchCancellation = null;
                StatusText.Text = $"等待视频播放：{state.Title}";
                return;
            }

            _latestState = state;
            UpdateLyricsForTrack(state);
            UpdatePlaybackStatus();
            UpdateOverlaySubtitle(state);
        }
        catch (JsonException)
        {
            StatusText.Text = "无法读取网页播放器状态。";
        }
    }

    private void UpdateLyricsForTrack(PlaybackState state)
    {
        var trackKey = GetTrackKey(state.Url, state.Title);
        if (trackKey.Length == 0)
        {
            if (string.IsNullOrWhiteSpace(_overlayTrackInfo))
            {
                _overlayTrackInfo = state.Title;
                _overlay.SetTrackInfo(_overlayTrackInfo);
            }
            return;
        }
        if (trackKey == _activeTrackKey)
            return;

        _activeTrackKey = trackKey;
        _lyrics = [];
        _lyricCandidates = [];
        _selectedLyricMatch = null;
        CandidateSelectButton.Visibility = Visibility.Collapsed;
        _lyricStatus = "正在匹配歌词…";
        var parsedTrack = SongLyricsService.ParseTrackQuery(state.Title);
        _overlayTrackInfo = string.IsNullOrWhiteSpace(parsedTrack.DisplayName)
            ? state.Title
            : parsedTrack.DisplayName;
        _overlay.SetTrackInfo(_overlayTrackInfo);
        _lyricsSearchCancellation?.Cancel();
        _lyricsSearchCancellation?.Dispose();
        _lyricsSearchCancellation = new CancellationTokenSource();
        _ = LoadLyricsAsync(trackKey, state.Title, state.Duration, _lyricsSearchCancellation.Token);
    }

    private async Task LoadLyricsAsync(string trackKey, string title, double duration, CancellationToken cancellationToken)
    {
        try
        {
            var result = await _lyricsService.FindLyricsAsync(title, duration, cancellationToken);
            if (cancellationToken.IsCancellationRequested || trackKey != _activeTrackKey)
                return;

            _lyricCandidates = result.Candidates;
            if (result.AutomaticMatch is { } automaticMatch)
            {
                await ApplyLyricsMatchAsync(automaticMatch, trackKey);
            }
            else if (_lyricCandidates.Count > 0)
            {
                _lyricStatus = "匹配有多个可能版本，请选择";
                CandidateSelectButton.Content = "选择歌词版本…";
                CandidateSelectButton.Visibility = Visibility.Visible;
            }
            else
                _lyricStatus = "未找到同步歌词";
            UpdatePlaybackStatus();
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
        }
        catch (HttpRequestException)
        {
            if (trackKey == _activeTrackKey)
            {
                _lyricStatus = "歌词源暂不可用";
                UpdatePlaybackStatus();
            }
        }
        catch (TimeoutException ex)
        {
            if (trackKey == _activeTrackKey)
            {
                _lyricStatus = ex.Message;
                UpdatePlaybackStatus();
            }
        }
        catch (JsonException)
        {
            if (trackKey == _activeTrackKey)
            {
                _lyricStatus = "歌词数据读取失败";
                UpdatePlaybackStatus();
            }
        }
        catch (TaskCanceledException)
        {
            if (trackKey == _activeTrackKey)
            {
                _lyricStatus = "歌词搜索超时";
                UpdatePlaybackStatus();
            }
        }
    }

    private async Task ApplyLyricsMatchAsync(LyricMatch match, string trackKey)
    {
        if (trackKey != _activeTrackKey)
            return;

        _lyrics = match.Lines;
        _selectedLyricMatch = match;
        _lyricStatus = "已匹配 LRCLIB 歌词";
        _overlayTrackInfo = string.IsNullOrWhiteSpace(match.Artist)
            ? match.Title
            : $"{match.Title} - {match.Artist}";
        _overlay.SetTrackInfo(_overlayTrackInfo);
        CandidateSelectButton.Content = "更换歌词版本…";
        CandidateSelectButton.Visibility = _lyricCandidates.Count > 1
            ? Visibility.Visible
            : Visibility.Collapsed;
        await SetNativeSubtitlesEnabledAsync(false);
        if (_latestState is { } state && GetTrackKey(state.Url, state.Title) == trackKey)
            UpdateOverlaySubtitle(state);
        UpdatePlaybackStatus();
    }

    private async void CandidateSelectButton_Click(object sender, RoutedEventArgs e)
    {
        if (_lyricCandidates.Count == 0 || _activeTrackKey.Length == 0)
            return;

        var dialog = new CandidateSelectionWindow(_lyricCandidates, _selectedLyricMatch) { Owner = this };
        if (dialog.ShowDialog() == true && dialog.SelectedMatch is { } match)
            await ApplyLyricsMatchAsync(match, _activeTrackKey);
    }

    private void UpdateOverlaySubtitle(PlaybackState state)
    {
        var isMatchedTrack = _lyrics.Count > 0 &&
            GetTrackKey(state.Url, state.Title) == _activeTrackKey;
        var line = isMatchedTrack ? FindLyricLine(state.Time) : state.Subtitle;
        if (string.IsNullOrWhiteSpace(line))
            _overlay.HideSubtitle();
        else
            _overlay.SetSubtitle(line);
    }

    private async Task SetNativeSubtitlesEnabledAsync(bool enabled)
    {
        if (!_browserReady)
            return;

        var script = $"window.__biliListenSetSubtitleEnabled?.({enabled.ToString().ToLowerInvariant()})";
        await Browser.CoreWebView2.ExecuteScriptAsync(script);
        foreach (var frame in _playerFrames.ToArray())
            await frame.ExecuteScriptAsync(script);
    }

    private void UpdatePlaybackStatus()
    {
        if (_latestState is not { } state)
            return;
        var captionStatus = state.SubtitleEnabled switch
        {
            true => "B 站字幕已开启",
            false when state.SubtitleAvailable => "B 站字幕已关闭",
            _ => ""
        };
        var details = new[] { captionStatus, _lyricStatus }
            .Where(detail => !string.IsNullOrEmpty(detail));
        var suffix = string.Concat(details.Select(detail => $"  ·  {detail}"));
        StatusText.Text = $"{(state.Paused ? "已暂停" : "正在播放")}  {state.Title}  {FormatTime(state.Time)} / {FormatTime(state.Duration)}{suffix}";
    }

    private string FindLyricLine(double time)
    {
        if (_lyrics.Count == 0)
            return "";

        var lo = 0;
        var hi = _lyrics.Count - 1;
        while (lo < hi)
        {
            var mid = (lo + hi + 1) / 2;
            if (_lyrics[mid].Start <= time)
                lo = mid;
            else
                hi = mid - 1;
        }

        if (_lyrics[lo].Start > time)
            return "";
        var nextStart = lo + 1 < _lyrics.Count ? _lyrics[lo + 1].Start : double.PositiveInfinity;
        return time < nextStart ? _lyrics[lo].Text : "";
    }

    private static string GetTrackKey(string url, string title)
    {
        if (Uri.TryCreate(url, UriKind.Absolute, out var uri))
        {
            var video = Regex.Match(url, @"BV[0-9A-Za-z]{10}", RegexOptions.IgnoreCase);
            var page = uri.Query.TrimStart('?').Split('&')
                .Select(part => part.Split('=', 2))
                .FirstOrDefault(parts => parts.Length == 2 && parts[0] == "p")?[1] ?? "1";
            if (video.Success)
                return $"{video.Value}#{page}#{title}";
        }
        return "";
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
        _latestState = null;
        _activeTrackKey = "";
        _lyrics = [];
        _lyricCandidates = [];
        _selectedLyricMatch = null;
        CandidateSelectButton.Visibility = Visibility.Collapsed;
        _lyricStatus = "";
        _overlayTrackInfo = "";
        _overlay.SetTrackInfo("");
        _lyricsSearchCancellation?.Cancel();
        _lyricsSearchCancellation?.Dispose();
        _lyricsSearchCancellation = null;
        AddressBox.Text = e.Uri;
    }

    private void NavigateButton_Click(object sender, RoutedEventArgs e) => NavigateTo(AddressBox.Text);

    private void SmallerSubtitle_Click(object sender, RoutedEventArgs e) => _overlay.AdjustSubtitleSize(-4);

    private void LargerSubtitle_Click(object sender, RoutedEventArgs e) => _overlay.AdjustSubtitleSize(4);

    private void SubtitleColor_Click(object sender, RoutedEventArgs e)
    {
        _overlay.CycleSubtitleColor();
        SubtitleColorButton.Content = "换字幕颜色";
    }

    private void SubtitleBackground_Click(object sender, RoutedEventArgs e)
    {
        _overlay.ToggleSubtitleBackground();
        SubtitleBackgroundButton.Content = SubtitleBackgroundButton.Content.ToString() == "隐藏底色"
            ? "显示底色"
            : "隐藏底色";
    }

    private void CompactMode_Click(object sender, RoutedEventArgs e)
    {
        _overlay.ToggleCompactMode();
        CompactModeButton.Content = CompactModeButton.Content.ToString() == "小窗模式"
            ? "恢复字幕窗"
            : "小窗模式";
    }

    private async void MuteButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_browserReady)
            return;

        try
        {
            var result = await Browser.CoreWebView2.ExecuteScriptAsync(
                "window.__biliListenToggleMute ? window.__biliListenToggleMute() : null");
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
        public string Url { get; set; } = "";
        public string Subtitle { get; set; } = "";
        public bool? SubtitleEnabled { get; set; }
        public bool SubtitleAvailable { get; set; }
        public double Time { get; set; }
        public double Duration { get; set; }
        public bool Paused { get; set; }
        public bool Muted { get; set; } = true;
        public bool NoVideo { get; set; }
    }
}
