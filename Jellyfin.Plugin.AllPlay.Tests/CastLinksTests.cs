using Xunit;

namespace Jellyfin.Plugin.AllPlay.Tests;

public class CastLinksTests
{
    private const string Item = "9b048974-d1fb-27a7-aa52-67d3a6762851";
    private const string Url = $"/videos/{Item}/master.m3u8?DeviceId=tv&MediaSourceId=abc&PlaySessionId=s1&ApiKey=SECRET&h264-level=30";
    private static readonly DateTime Now = new(2026, 12, 31, 0, 0, 0, DateTimeKind.Utc);
    private readonly CastLinks _links = new();

    [Fact]
    public void Each_link_is_long_random_and_says_nothing_about_the_key()
    {
        var a = _links.Create(Url, Now)!;
        var b = _links.Create(Url, Now)!;
        Assert.NotEqual(a, b);
        Assert.Matches("^[0-9a-f]{64}$", a);
    }

    [Theory]
    [InlineData("")]
    [InlineData("/Users?ApiKey=SECRET")]
    [InlineData("http://192.0.2.1/videos/" + Item + "/master.m3u8?ApiKey=SECRET")]
    [InlineData("/videos/" + Item + "/../../Users/master.m3u8?ApiKey=SECRET")]
    [InlineData("/videos/" + Item + "/master.m3u8")]
    [InlineData("/videos/" + Item + "/master.m3u8?DeviceId=tv")]
    public void Only_a_converted_video_can_be_linked(string url) => Assert.Null(_links.Create(url, Now));

    [Fact]
    public void A_link_ends_when_removed_or_after_twelve_hours()
    {
        var id = _links.Create(Url, Now)!;
        Assert.NotNull(_links.Find(id, Now.AddHours(11.9)));
        Assert.Null(_links.Find(id, Now.AddHours(12.1)));

        id = _links.Create(Url, Now)!;
        _links.Remove(id);
        Assert.Null(_links.Find(id, Now));
        Assert.Null(_links.Find("nonsense", Now));
    }

    [Fact]
    public void Asks_Jellyfin_for_the_same_video_with_the_key()
    {
        var cast = _links.Find(_links.Create(Url, Now)!, Now)!;
        const string Query = "DeviceId=tv&MediaSourceId=abc&PlaySessionId=s1&ApiKey=SECRET&h264-level=30";
        Assert.Equal($"/videos/{Item}/master.m3u8?{Query}", cast.Upstream("master.m3u8", null, null));
        Assert.Equal($"/videos/{Item}/main.m3u8?{Query}", cast.Upstream("main.m3u8", null, null));
        Assert.Equal($"/videos/{Item}/hls1/main/12.ts?{Query}&runtimeTicks=5&actualSegmentLengthTicks=6", cast.Upstream("hls1/main/12.ts", 5, 6));
    }

    [Theory]
    [InlineData("stream")]
    [InlineData("../../Users")]
    [InlineData("hls1/main/../../x.ts")]
    [InlineData("hls1/main/1.ts/x")]
    [InlineData("hls1/main/1.ts\n")]
    [InlineData("")]
    public void Nothing_else_can_be_reached(string path) =>
        Assert.Null(_links.Find(_links.Create(Url, Now)!, Now)!.Upstream(path, null, null));

    [Fact]
    public void The_playlist_the_tv_gets_has_no_key()
    {
        var text = CastLinks.Clean("#EXTM3U\n#EXTINF:10, nodesc\nhls1/main/1.ts?DeviceId=tv&ApiKey=SECRET&runtimeTicks=5&actualSegmentLengthTicks=6\r\nmain.m3u8?ApiKey=SECRET\n");
        Assert.Equal("#EXTM3U\n#EXTINF:10, nodesc\nhls1/main/1.ts?runtimeTicks=5&actualSegmentLengthTicks=6\nmain.m3u8\n", text);
    }

    [Fact]
    public void A_playlist_line_that_names_other_files_is_dropped_with_its_key()
    {
        var text = CastLinks.Clean("#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,URI=\"x/subtitles.m3u8?ApiKey=SECRET\"\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmain.m3u8?ApiKey=SECRET");
        Assert.DoesNotContain("SECRET", text);
        Assert.Contains("#EXT-X-STREAM-INF:BANDWIDTH=1\nmain.m3u8", text);
    }
}
