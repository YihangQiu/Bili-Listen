using System.Globalization;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text;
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
    private static readonly Regex BracketContent = new(
        @"[【\[(（]([^】\])）]+)[】\])）]",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);
    private static readonly Regex VersionSuffix = new(
        @"\s*[（(](?:live|现场|伴奏|instrumental|karaoke|cover|翻唱|remix|版|ver\.?)[^）)]*[）)]\s*$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly string[] NoiseTags =
    [
        "4k", "8k", "1080p", "720p", "60fps", "官方", "官方版", "高清", "超清", "无损",
        "歌词", "歌词版", "动态歌词", "中字", "字幕", "修复", "完整版", "mv", "lyrics",
        "live", "现场", "伴奏", "instrumental", "karaoke", "cover", "翻唱", "remix"
    ];
    private static readonly string[] GenericArtistWords =
    [
        "合集", "歌单", "精选", "经典", "华语", "欧美", "粤语", "老歌", "热歌", "热门", "歌曲", "音乐"
    ];
    private static readonly string[][] ArtistAliases =
    [
        ["周杰伦", "Jay Chou"],
        ["邓紫棋", "G.E.M.", "GEM Tang", "Gloria Tang"],
        ["陈奕迅", "Eason Chan"],
        ["林俊杰", "JJ Lin"],
        ["蔡依林", "Jolin Tsai"],
        ["薛之谦", "Joker Xue"],
        ["张学友", "Jacky Cheung"],
        ["王菲", "Faye Wong"],
        ["张惠妹", "A-Mei"],
        ["邓丽君", "Teresa Teng"],
        ["李荣浩", "Li Ronghao"],
        ["张韶涵", "Angela Chang"],
        ["周深", "Zhou Shen"],
        ["毛不易", "Mao Buyi"],
        ["五月天", "Mayday"],
        ["许嵩", "Vae"],
        ["王力宏", "Leehom Wang", "Lee-Hom Wang", "Wang Lee-Hom", "Wang Li-Hong", "Wang Leehom", "Li-Hong Wang"],
        ["陶喆", "David Tao"],
        ["莫文蔚", "Karen Mok", "Mavis Fan"],
        ["苏打绿", "Sodagreen"]
    ];

    public async Task<LyricSearchResult> FindLyricsAsync(
        string pageTitle, double videoDuration, CancellationToken cancellationToken)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(25));
        var searchToken = timeout.Token;
        var query = ParseTrackQuery(pageTitle);
        if (query.SearchTerms.Count == 0)
            return LyricSearchResult.Empty;

        var matches = new List<LyricMatch>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            foreach (var searchTerm in query.SearchTerms)
            {
                var encodedQuery = Uri.EscapeDataString(searchTerm);
                using var response = await Client.GetAsync(
                    $"https://lrclib.net/api/search?q={encodedQuery}",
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

                    var candidateDuration = GetDouble(item, "duration");
                    var album = GetString(item, "albumName");
                    var score = ScoreCandidate(
                        candidateTitle, artist, candidateDuration, query, videoDuration);
                    if (score.TitleScore == 0 || score.DurationDelta > 90)
                        continue;

                    var key = $"{Normalize(candidateTitle)}:{Normalize(artist)}:{candidateDuration}:{syncedLyrics}";
                    if (seen.Add(key))
                    {
                        var lines = ParseLrc(syncedLyrics);
                        if (lines.Count > 0)
                            matches.Add(new LyricMatch(
                                candidateTitle, artist, album, candidateDuration, score.Total, lines));
                    }
                }
            }
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TimeoutException("歌词搜索超过 25 秒，已停止本次匹配。");
        }

        var ranked = CollapseEquivalentCandidates(matches, videoDuration)
            .Take(8)
            .ToArray();
        if (ranked.Length == 0)
            return LyricSearchResult.Empty;

        var automaticMatch = ChooseAutomaticMatch(ranked, query, videoDuration);
        return automaticMatch is not null
            ? new LyricSearchResult(automaticMatch, ranked)
            : new LyricSearchResult(null, ranked);
    }

    internal static TrackQuery ParseTrackQuery(string pageTitle)
    {
        var raw = TitleSuffix.Replace(pageTitle, "").Trim();
        if (raw.Length is < 2 or > 160)
            return TrackQuery.Empty;

        var artistHints = new List<string>();
        var titleText = BracketContent.Replace(raw, match =>
        {
            var value = match.Groups[1].Value.Trim();
            if (IsLikelyArtist(value))
                artistHints.Add(value);
            return " ";
        });
        titleText = Regex.Replace(titleText, @"\s+", " ").Trim();
        var parts = TitleSeparator.Split(titleText)
            .Select(part => part.Trim())
            .Where(part => Normalize(part).Length >= 2)
            .ToArray();

        var variants = new List<TrackVariant>();
        if (parts.Length >= 2)
        {
            // Video titles use both "artist - song" and "song - artist" conventions.
            AddVariant(variants, StripVersionSuffix(parts[1]), parts[0]);
            AddVariant(variants, StripVersionSuffix(parts[0]), parts[1]);
        }
        else
        {
            var title = StripVersionSuffix(titleText);
            if (artistHints.Count > 0)
            {
                foreach (var artist in artistHints)
                    AddVariant(variants, title, artist);
            }
            else
                AddVariant(variants, title, "");
        }

        var terms = new List<string>();
        foreach (var variant in variants.Take(4))
        {
            if (variant.Artist.Length > 0)
                AddDistinct(terms, $"{variant.Artist} {variant.Title}");
            AddDistinct(terms, variant.Title);
        }
        AddDistinct(terms, raw);

        var displayName = variants.Count == 0 ? "" :
            string.Join(" - ", new[] { variants[0].Title, variants[0].Artist }
                .Where(value => !string.IsNullOrWhiteSpace(value)));
        var searchTerms = terms
            .SelectMany(term => new[] { term, ToSimplifiedChinese(term) })
            .Distinct(StringComparer.Ordinal)
            .Take(6)
            .ToArray();
        return new TrackQuery(variants, searchTerms, displayName);
    }

    internal static CandidateScore ScoreCandidate(
        string title, string artist, double candidateDuration, TrackQuery query, double videoDuration)
    {
        var normalizedTitle = Normalize(title);
        var normalizedArtist = Normalize(artist);
        var best = new CandidateScore(0, 0, 0, 0, 0);
        foreach (var variant in query.Variants)
        {
            var expectedTitle = Normalize(variant.Title);
            var titleScore = expectedTitle.Length == 0 ? 0 :
                normalizedTitle == expectedTitle ? 1d :
                normalizedTitle.Contains(expectedTitle, StringComparison.Ordinal) ||
                expectedTitle.Contains(normalizedTitle, StringComparison.Ordinal) ? 0.7d : 0d;
            if (titleScore == 0)
                continue;

            var artistScore = ArtistSimilarity(variant.Artist, artist);

            var delta = DurationDelta(candidateDuration, videoDuration);
            var durationScore = candidateDuration <= 0 || videoDuration <= 0 ? 0.5d :
                delta <= 5 ? 1d :
                delta <= 20 ? 1d - (delta - 5) / 15d * 0.4d :
                delta <= 45 ? 0.6d - (delta - 20) / 25d * 0.4d :
                delta <= 90 ? 0.2d - (delta - 45) / 45d * 0.2d : 0d;
            var total = 0.45 * durationScore + 0.35 * titleScore + 0.2 * artistScore;
            if (total > best.Total)
                best = new CandidateScore(total, titleScore, artistScore, durationScore, delta);
        }
        return best;
    }

    internal static LyricMatch? ChooseAutomaticMatch(
        IReadOnlyList<LyricMatch> ranked, TrackQuery query, double videoDuration)
    {
        if (ranked.Count == 0)
            return null;

        var top = ranked[0];
        var runnerUpScore = ranked.Count > 1 ? ranked[1].Score : 0;
        var hasEnoughEvidence = HasEnoughEvidence(top, query, videoDuration);
        var clearWinner = ranked.Count == 1 || top.Score - runnerUpScore >= 0.04;
        return hasEnoughEvidence && clearWinner ? top : null;
    }

    internal static IReadOnlyList<LyricMatch> CollapseEquivalentCandidates(
        IEnumerable<LyricMatch> candidates, double videoDuration)
    {
        var ranked = candidates
            .OrderByDescending(match => match.Score)
            .ThenBy(match => DurationDelta(match.Duration, videoDuration))
            .ToList();
        var distinct = new List<LyricMatch>();
        foreach (var candidate in ranked)
        {
            if (distinct.Any(existing => SameRecording(existing, candidate)))
                continue;
            distinct.Add(candidate);
        }
        return distinct;
    }

    internal static double ArtistSimilarity(string expectedArtist, string candidateArtist)
    {
        var expected = Normalize(expectedArtist);
        var candidate = Normalize(candidateArtist);
        if (expected.Length == 0)
            return 0.6;
        if (candidate.Length == 0)
            return 0.4;
        if (expected == candidate)
            return 1;
        if (ShareKnownAlias(expected, candidate))
            return 1;
        if (candidate.Contains(expected, StringComparison.Ordinal) ||
            expected.Contains(candidate, StringComparison.Ordinal))
            return 0.8;
        return 0.4;
    }

    private static bool HasEnoughEvidence(LyricMatch match, TrackQuery query, double videoDuration)
    {
        var score = ScoreCandidate(match.Title, match.Artist, match.Duration, query, videoDuration);
        return score.TitleScore >= 0.7 &&
            (score.DurationScore >= 0.6 || score.ArtistScore >= 0.8);
    }

    private static double DurationDelta(double candidateDuration, double videoDuration) =>
        candidateDuration > 0 && videoDuration > 0
            ? Math.Abs(candidateDuration - videoDuration)
            : 0;

    private static string StripVersionSuffix(string value) =>
        VersionSuffix.Replace(value, "").Trim();

    private static bool IsLikelyArtist(string value)
    {
        var normalized = Normalize(value);
        return normalized.Length is >= 2 and <= 24 &&
            !NoiseTags.Any(tag => normalized.Contains(Normalize(tag), StringComparison.Ordinal)) &&
            !GenericArtistWords.Any(word => value.Contains(word, StringComparison.OrdinalIgnoreCase));
    }

    private static bool IsNoiseOnly(string value)
    {
        var normalized = Normalize(value);
        return normalized.Length == 0 ||
            NoiseTags.Any(tag => normalized == Normalize(tag));
    }

    private static void AddDistinct(List<string> values, string value)
    {
        var normalized = Normalize(value);
        if (normalized.Length > 0 && values.All(existing => Normalize(existing) != normalized))
            values.Add(value.Trim());
    }

    private static void AddVariant(List<TrackVariant> variants, string title, string artist)
    {
        title = title.Trim();
        artist = artist.Trim();
        if (Normalize(title).Length < 2 || IsNoiseOnly(title) ||
            (artist.Length > 0 && !IsLikelyArtist(artist)))
            return;
        if (variants.All(existing =>
            Normalize(existing.Title) != Normalize(title) ||
            Normalize(existing.Artist) != Normalize(artist)))
            variants.Add(new TrackVariant(title, artist));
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
        string.Concat(ToSimplifiedChinese(value.Normalize(NormalizationForm.FormKC))
            .Where(char.IsLetterOrDigit)).ToLowerInvariant();

    private static bool ShareKnownAlias(string left, string right) =>
        ArtistAliases.Any(group =>
        {
            var aliases = group.Select(Normalize).ToArray();
            return aliases.Contains(left, StringComparer.Ordinal) &&
                aliases.Contains(right, StringComparer.Ordinal);
        });

    private static bool SameRecording(LyricMatch left, LyricMatch right)
    {
        if (Normalize(left.Title) != Normalize(right.Title))
            return false;

        var leftArtist = Normalize(left.Artist);
        var rightArtist = Normalize(right.Artist);
        var closeDuration = left.Duration > 0 && right.Duration > 0 &&
            Math.Abs(left.Duration - right.Duration) <= 10;
        if (!closeDuration)
            return leftArtist == rightArtist && (left.Duration <= 0 || right.Duration <= 0);

        if (leftArtist == rightArtist || ShareKnownAlias(leftArtist, rightArtist))
            return true;
        return HasMatchingLyricsAndTiming(left.Lines, right.Lines);
    }

    private static bool HasMatchingLyricsAndTiming(
        IReadOnlyList<TimedLyric> left, IReadOnlyList<TimedLyric> right)
    {
        var a = left.Select(line => (Time: line.Start, Text: Normalize(line.Text)))
            .Where(line => line.Text.Length >= 2).ToArray();
        var b = right.Select(line => (Time: line.Start, Text: Normalize(line.Text)))
            .Where(line => line.Text.Length >= 2).ToArray();
        if (Math.Min(a.Length, b.Length) < 5)
            return false;

        var scores = new double[a.Length + 1, b.Length + 1];
        var directions = new byte[a.Length + 1, b.Length + 1];
        for (var i = 1; i <= a.Length; i++)
        {
            for (var j = 1; j <= b.Length; j++)
            {
                if (scores[i - 1, j] >= scores[i, j - 1])
                {
                    scores[i, j] = scores[i - 1, j];
                    directions[i, j] = 1;
                }
                else
                {
                    scores[i, j] = scores[i, j - 1];
                    directions[i, j] = 2;
                }

                var lineSimilarity = TextSimilarity(a[i - 1].Text, b[j - 1].Text);
                if (lineSimilarity >= 0.62 &&
                    scores[i - 1, j - 1] + lineSimilarity >= scores[i, j])
                {
                    scores[i, j] = scores[i - 1, j - 1] + lineSimilarity;
                    directions[i, j] = 3;
                }
            }
        }

        var aligned = new List<(double LeftTime, double RightTime)>();
        var row = a.Length;
        var column = b.Length;
        while (row > 0 && column > 0)
        {
            switch (directions[row, column])
            {
                case 3:
                    aligned.Add((a[row - 1].Time, b[column - 1].Time));
                    row--;
                    column--;
                    break;
                case 1:
                    row--;
                    break;
                default:
                    column--;
                    break;
            }
        }

        var requiredLines = Math.Min(6, Math.Ceiling(Math.Min(a.Length, b.Length) * 0.65));
        if (aligned.Count < requiredLines ||
            scores[a.Length, b.Length] / Math.Max(a.Length, b.Length) < 0.65)
            return false;

        var offsets = aligned.Select(pair => pair.RightTime - pair.LeftTime).Order().ToArray();
        var medianOffset = Median(offsets);
        if (Math.Abs(medianOffset) > 20)
            return false;

        var closeTimings = offsets.Count(offset => Math.Abs(offset - medianOffset) <= 5);
        return closeTimings >= Math.Ceiling(aligned.Count * 0.75);
    }

    private static double TextSimilarity(string left, string right)
    {
        if (left == right)
            return 1;
        if (left.Length == 0 || right.Length == 0)
            return 0;

        var previous = new int[right.Length + 1];
        var current = new int[right.Length + 1];
        for (var j = 0; j <= right.Length; j++)
            previous[j] = j;

        for (var i = 1; i <= left.Length; i++)
        {
            current[0] = i;
            for (var j = 1; j <= right.Length; j++)
            {
                var substitution = left[i - 1] == right[j - 1] ? 0 : 1;
                current[j] = Math.Min(
                    Math.Min(current[j - 1] + 1, previous[j] + 1),
                    previous[j - 1] + substitution);
            }
            (previous, current) = (current, previous);
        }

        return 1d - (double)previous[right.Length] / Math.Max(left.Length, right.Length);
    }

    private static double Median(IReadOnlyList<double> sortedValues) =>
        sortedValues.Count % 2 == 0
            ? (sortedValues[sortedValues.Count / 2 - 1] + sortedValues[sortedValues.Count / 2]) / 2
            : sortedValues[sortedValues.Count / 2];

    private static string ToSimplifiedChinese(string value) => MapChinese(value, 0x02000000, "zh-CN");

    private static string MapChinese(string value, uint flags, string localeName)
    {
        if (!OperatingSystem.IsWindows() || value.Length == 0)
            return value;

        var destination = new StringBuilder(value.Length * 2);
        var length = LCMapStringEx(
            localeName, flags, value, value.Length, destination, destination.Capacity,
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        return length > 0 ? destination.ToString(0, length) : value;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int LCMapStringEx(
        string localeName,
        uint mapFlags,
        string source,
        int sourceLength,
        StringBuilder destination,
        int destinationLength,
        IntPtr versionInformation,
        IntPtr reserved,
        IntPtr sortHandle);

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
internal sealed record TrackQuery(
    IReadOnlyList<TrackVariant> Variants,
    IReadOnlyList<string> SearchTerms,
    string DisplayName)
{
    public static TrackQuery Empty { get; } = new([], [], "");
}

internal sealed record TrackVariant(string Title, string Artist);

internal sealed record CandidateScore(
    double Total, double TitleScore, double ArtistScore, double DurationScore, double DurationDelta);

internal sealed record LyricMatch(
    string Title,
    string Artist,
    string Album,
    double Duration,
    double Score,
    IReadOnlyList<TimedLyric> Lines)
{
    public string DisplayName =>
        string.Join(" - ", new[] { Title, Artist }.Where(value => !string.IsNullOrWhiteSpace(value))) +
        (string.IsNullOrWhiteSpace(Album) ? "" : $"  ({Album})") +
        (Duration <= 0 ? "" : $"  [{TimeSpan.FromSeconds(Duration):m\\:ss}]");
}

internal sealed record LyricSearchResult(
    LyricMatch? AutomaticMatch,
    IReadOnlyList<LyricMatch> Candidates)
{
    public static LyricSearchResult Empty { get; } = new(null, []);
}
