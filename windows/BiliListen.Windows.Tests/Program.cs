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

Console.WriteLine("Song lyric parser checks passed.");

static void Require(bool condition, string message)
{
    if (!condition)
        throw new InvalidOperationException(message);
}
