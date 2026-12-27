using System.Globalization;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace BiliListen.Windows;

internal sealed class SongLyricsService
{
    private static readonly HttpClient Client = CreateClient();

    private static readonly Regex TimeTag = new(
        @"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex TitleSuffix = new(
        @"(?:[_\-\s]*哔哩哔哩[_\-\s]*bilibili|[_\-\s]*bilibili)$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex TitleSeparator = new(
        @"\s+-\s+|[—–|丨_]+",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    public async Task<LyricMatch?> FindLyricsAsync(
        string pageTitle, double videoDuration, CancellationToken cancellationToken)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(25));
        var searchToken = timeout.Token;
        var title = TitleSuffix.Replace(pageTitle, "").Trim();
        if (title.Length is < 2 or > 160)
            return null;

        var titleOptions = TitleSeparator.Split(title)
            .Select(part => part.Trim())
            .Where(part => Normalize(part).Length >= 2)
            .Prepend(title)
            .DistinctBy(Normalize)
            .Take(4)
            .ToArray();
        var normalizedTitles = titleOptions.Select(Normalize).ToArray();
        var matches = new List<(int TitleScore, double DurationDelta, string Title, string Artist, string Lyrics)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            foreach (var searchTerm in titleOptions)
            {
                var query = Uri.EscapeDataString(searchTerm);
                using var response = await Client.GetAsync(
                    $"https://lrclib.net/api/search?q={query}",
                    HttpCompletionOption.ResponseHeadersRead,
                    searchToken);
                response.EnsureSuccessStatusCode();

                await using var stream = await response.Content.ReadAsStreamAsync(searchToken);
                using var document = await JsonDocument.ParseAsync(stream, cancellationToken: searchToken);
                if (document.RootElement.ValueKind != JsonValueKind.Array)
                    continue;

                foreach (var item in document.RootElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object)
                        continue;

                    var candidateTitle = GetString(item, "trackName");
                    var artist = GetString(item, "artistName");
                    var syncedLyrics = GetString(item, "syncedLyrics");
                    if (string.IsNullOrWhiteSpace(candidateTitle) || string.IsNullOrWhiteSpace(syncedLyrics))
                        continue;

                    var normalizedCandidate = Normalize(candidateTitle);
                    var titleScore = normalizedTitles.Any(candidate => normalizedCandidate == candidate) ? 2 :
                        normalizedTitles.Any(candidate =>
                            normalizedCandidate.Contains(candidate, StringComparison.Ordinal) ||
                            candidate.Contains(normalizedCandidate, StringComparison.Ordinal)) ? 1 : 0;
                    if (titleScore == 0)
                        continue;

                    var candidateDuration = GetDouble(item, "duration");
                    var durationDelta = videoDuration > 0 && candidateDuration > 0
                        ? Math.Abs(videoDuration - candidateDuration)
                        : 0;
                    if (durationDelta > 60)
                        continue;

                    var key = $"{normalizedCandidate}:{candidateDuration}:{syncedLyrics}";
                    if (seen.Add(key))
                        matches.Add((titleScore, durationDelta, candidateTitle, artist, syncedLyrics));
                }

                if (matches.Any(match => match.TitleScore == 2 && match.DurationDelta <= 5))
                    break;
            }
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TimeoutException("歌词搜索超过 25 秒，已停止本次匹配。");
        }

        var best = matches
            .OrderByDescending(match => match.TitleScore)
            .ThenBy(match => match.DurationDelta)
            .FirstOrDefault();
        if (best.Lyrics is null)
            return null;

        var lines = ParseLrc(best.Lyrics);
        return lines.Count == 0 ? null : new LyricMatch(best.Title, best.Artist, lines);
    }

    internal static IReadOnlyList<TimedLyric> ParseLrc(string text)
    {
        var entries = new List<(double Time, string Text)>();
        foreach (var rawLine in text.TrimStart('\uFEFF').Split('\n'))
        {
            var line = rawLine.TrimEnd('\r');
            var tags = TimeTag.Matches(line);
            if (tags.Count == 0)
                continue;

            var lyricText = TimeTag.Replace(line, "").Trim();
            foreach (Match tag in tags)
            {
                var minutes = int.Parse(tag.Groups[1].Value, CultureInfo.InvariantCulture);
                var seconds = int.Parse(tag.Groups[2].Value, CultureInfo.InvariantCulture);
                var fractionText = tag.Groups[3].Value;
                var fraction = fractionText.Length switch
                {
                    1 => int.Parse(fractionText, CultureInfo.InvariantCulture) / 10d,
                    2 => int.Parse(fractionText, CultureInfo.InvariantCulture) / 100d,
                    3 => int.Parse(fractionText, CultureInfo.InvariantCulture) / 1000d,
                    _ => 0d
                };
                entries.Add((minutes * 60 + seconds + fraction, lyricText));
            }
        }

        return entries
            .OrderBy(entry => entry.Time)
            .Select(entry => new TimedLyric(entry.Time, entry.Text))
            .ToArray();
    }

    internal static string Normalize(string value) =>
        string.Concat(value.Where(char.IsLetterOrDigit)).ToLowerInvariant();

    private static HttpClient CreateClient()
    {
        var client = new HttpClient { Timeout = TimeSpan.FromSeconds(12) };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("BiliListen-Windows/0.1");
        return client;
    }

    private static string GetString(JsonElement element, string property) =>
        element.TryGetProperty(property, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? ""
            : "";

    private static double GetDouble(JsonElement element, string property) =>
        element.TryGetProperty(property, out var value) && value.TryGetDouble(out var number)
            ? number
            : 0;
}

internal sealed record TimedLyric(double Start, string Text);
internal sealed record LyricMatch(string Title, string Artist, IReadOnlyList<TimedLyric> Lines);
