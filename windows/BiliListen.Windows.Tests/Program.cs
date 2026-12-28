using BiliListen.Windows;

var lyrics = SongLyricsService.ParseLrc(
    "\uFEFF[00:01.2][00:03.45]第一行\r\n[00:04:000]第二行\r\n[ar:歌手]");

Require(lyrics.Count == 3, "multiple timestamps should create individual timed entries");
Require(lyrics[0] == new TimedLyric(1.2, "第一行"), "one-digit fractions should be tenths");
Require(lyrics[1] == new TimedLyric(3.45, "第一行"), "two-digit fractions should be hundredths");
Require(lyrics[2] == new TimedLyric(4, "第二行"), "metadata should be ignored and three-digit fractions supported");
Require(SongLyricsService.Normalize("周杰伦 - 晴天") == SongLyricsService.Normalize("周杰伦晴天"),
    "title normalization should ignore separators");

var bracketedTitle = SongLyricsService.ParseTrackQuery("【周杰伦】晴天_哔哩哔哩_bilibili");
Require(bracketedTitle.Variants.Any(variant =>
        variant.Title == "晴天" && variant.Artist == "周杰伦"),
    "bracketed artist hints should pair with the song title");
Require(bracketedTitle.DisplayName == "晴天 - 周杰伦",
    "song and artist should be available for display before lyric matching completes");

var separatedTitle = SongLyricsService.ParseTrackQuery("周杰伦 - 晴天");
Require(separatedTitle.Variants.Any(variant =>
        variant.Title == "晴天" && variant.Artist == "周杰伦"),
    "artist-title video naming should be parsed");
Require(separatedTitle.Variants.Any(variant =>
        variant.Title == "周杰伦" && variant.Artist == "晴天"),
    "title-artist video naming should remain a candidate interpretation");

var ambiguousQuery = SongLyricsService.ParseTrackQuery("晴天");
var ambiguousCandidates = new[]
{
    new LyricMatch("晴天", "歌手甲", "", 240, 0.875, []),
    new LyricMatch("晴天", "歌手乙", "", 240, 0.875, [])
};
Require(SongLyricsService.ChooseAutomaticMatch(ambiguousCandidates, ambiguousQuery, 240) is null,
    "same-title, same-duration candidates without artist evidence should require manual selection");
var duplicateLyricRecords = new[]
{
    new LyricMatch("晴天", "Jay Chou", "Album A", 240, 0.9, [new TimedLyric(1, "line one")]),
    new LyricMatch("晴天", "周杰伦", "Album B", 242, 0.89, [new TimedLyric(1, "line 1")]),
    new LyricMatch("晴天", "歌手乙", "Album C", 240, 0.88, [new TimedLyric(1, "line two")])
};
var distinctLyricCandidates = SongLyricsService.CollapseEquivalentCandidates(duplicateLyricRecords, 240);
Require(distinctLyricCandidates.Count == 2,
    "different lyric records for the same recording and known artist aliases should collapse to one candidate");
Require(distinctLyricCandidates[0] == duplicateLyricRecords[0],
    "the highest-ranked lyric record should represent the collapsed recording");
var wangLeehomRecords = new[]
{
    new LyricMatch("我们的歌", "Lee-Hom Wang", "大马 Music Man 纪念精选辑", 247, 0.92, []),
    new LyricMatch("我们的歌", "Wang Lee-Hom", "改变自己", 246, 0.92, []),
    new LyricMatch("我们的歌", "Wang Li-Hong", "大马Music Man 纪念精选辑", 248, 0.92, []),
    new LyricMatch("我们的歌", "Wang Li-Hong", "改变自己", 246, 0.92, []),
    new LyricMatch("我们的歌", "王一只", "我们的歌", 193, 0.47, [])
};
var wangLeehomCandidates = SongLyricsService.CollapseEquivalentCandidates(wangLeehomRecords, 246);
Require(wangLeehomCandidates.Count == 2,
    "Lee-Hom Wang romanization variants should collapse while a different singer remains selectable");
Require(SongLyricsService.ChooseAutomaticMatch(
        wangLeehomCandidates, SongLyricsService.ParseTrackQuery("我们的歌"), 246) == wangLeehomCandidates[0],
    "a clear duration match should automatically choose the matching recording in the example");

var artistQuery = SongLyricsService.ParseTrackQuery("【歌手甲】晴天");
var rightArtistScore = SongLyricsService.ScoreCandidate("晴天", "歌手甲", 240, artistQuery, 240);
var wrongArtistScore = SongLyricsService.ScoreCandidate("晴天", "歌手乙", 240, artistQuery, 240);
Require(rightArtistScore.Total > wrongArtistScore.Total,
    "artist evidence should rank the matching performer ahead of a same-title candidate");
var rightArtist = new LyricMatch("晴天", "歌手甲", "", 240, rightArtistScore.Total, []);
var wrongArtist = new LyricMatch("晴天", "歌手乙", "", 240, wrongArtistScore.Total, []);
Require(SongLyricsService.ChooseAutomaticMatch(
        [rightArtist, wrongArtist], artistQuery, 240) == rightArtist,
    "a clearly identified artist should allow a confident automatic match");
var titleOnlyQuery = SongLyricsService.ParseTrackQuery("晴天");
var closeDurationMatch = new LyricMatch("晴天", "歌手甲", "", 240, 0.92, []);
var distantDurationMatch = new LyricMatch("晴天", "歌手乙", "", 280, 0.596, []);
Require(SongLyricsService.ChooseAutomaticMatch(
        [closeDurationMatch, distantDurationMatch], titleOnlyQuery, 240) == closeDurationMatch,
    "a clearly closer duration should automatically resolve same-title candidates without artist hints");
Require(SongLyricsService.ArtistSimilarity("周杰伦", "Jay Chou") == 1,
    "known Chinese and English artist names should be treated as aliases");
Require(SongLyricsService.ArtistSimilarity("王力宏", "Wang Li-Hong") == 1,
    "alternate romanizations of Wang Leehom should match the Chinese name");
var commonTimedLyrics = Enumerable.Range(0, 8)
    .Select(index => new TimedLyric(index * 20, $"lyric line {index}"))
    .ToArray();
var genericRomanizationRecords = new[]
{
    new LyricMatch("我们的歌", "Unknown Romanization A", "Album One", 247, 0.92, commonTimedLyrics),
    new LyricMatch("我们的歌", "Unknown Romanization B", "Album Two", 246, 0.91,
        commonTimedLyrics.Select((line, index) =>
            new TimedLyric(line.Start + 3, index % 2 == 0
                ? line.Text.Replace("line", "lines", StringComparison.Ordinal)
                : $"{line.Text}!")).ToArray()),
    new LyricMatch("我们的歌", "Different Singer", "Cover", 247, 0.90,
        Enumerable.Range(0, 8).Select(index => new TimedLyric(index * 20, $"different lyric {index}")).ToArray())
};
Require(SongLyricsService.CollapseEquivalentCandidates(genericRomanizationRecords, 246).Count == 2,
    "fuzzy lyric alignment should collapse romanization variants with shifted timestamps but preserve a different cover");
if (OperatingSystem.IsWindows())
{
    Require(SongLyricsService.Normalize("周傑倫") == SongLyricsService.Normalize("周杰伦"),
        "traditional and simplified Chinese should normalize consistently on Windows");
    Require(SongLyricsService.ParseTrackQuery("周傑倫 - 晴天").SearchTerms
            .Contains("周杰伦 晴天", StringComparer.Ordinal),
        "Windows search should include simplified query variants for traditional Chinese titles");
    var traditionalLyrics = new[]
    {
        "風在吹", "雨落在窗前", "我還記得那一天", "你說過的誓言", "街燈慢慢熄滅", "夢回到從前"
    };
    var simplifiedLyrics = new[]
    {
        "风在吹", "雨落在窗前", "我还记得那一天", "你说过的誓言", "街灯慢慢熄灭", "梦回到从前"
    };
    var scriptVariantCandidates = new[]
    {
        new LyricMatch("我们的歌", "Artist A", "", 247, 0.9,
            traditionalLyrics.Select((text, index) => new TimedLyric(index * 30, text)).ToArray()),
        new LyricMatch("我们的歌", "Artist B", "", 246, 0.9,
            simplifiedLyrics.Select((text, index) => new TimedLyric(index * 30 + 1, text)).ToArray())
    };
    Require(SongLyricsService.CollapseEquivalentCandidates(scriptVariantCandidates, 246).Count == 1,
        "traditional and simplified lyric text should identify the same recording without Bilibili captions");
}

Console.WriteLine("Song lyric parser checks passed.");

static void Require(bool condition, string message)
{
    if (!condition)
        throw new InvalidOperationException(message);
}
