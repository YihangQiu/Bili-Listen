using BiliListen.Windows;

var lyrics = SongLyricsService.ParseLrc(
    "\uFEFF[00:01.2][00:03.45]第一行\r\n[00:04:000]第二行\r\n[ar:歌手]");

Require(lyrics.Count == 3, "multiple timestamps should create individual timed entries");
Require(lyrics[0] == new TimedLyric(1.2, "第一行"), "one-digit fractions should be tenths");
Require(lyrics[1] == new TimedLyric(3.45, "第一行"), "two-digit fractions should be hundredths");
Require(lyrics[2] == new TimedLyric(4, "第二行"), "metadata should be ignored and three-digit fractions supported");
Require(SongLyricsService.Normalize("周杰伦 - 晴天") == SongLyricsService.Normalize("周杰伦晴天"),
    "title normalization should ignore separators");

Console.WriteLine("Song lyric parser checks passed.");

static void Require(bool condition, string message)
{
    if (!condition)
        throw new InvalidOperationException(message);
}
