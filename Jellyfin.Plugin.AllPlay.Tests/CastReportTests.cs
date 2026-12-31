using System.Text;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Xunit;

namespace Jellyfin.Plugin.AllPlay.Tests;

public class CastReportTests
{
    private const string Item = "9b048974d1fb27a7aa5267d3a6762851";
    private static readonly DateTime Now = new(2027, 1, 1, 0, 0, 0, DateTimeKind.Utc);
    private readonly CastReport _report = new();

    private static DefaultHttpContext Request(string method, string path, string query = "", string body = "", params (string Name, string Value)[] headers)
    {
        var context = new DefaultHttpContext();
        context.Request.Method = method;
        context.Request.Path = path;
        context.Request.QueryString = new QueryString(query);
        context.Request.Body = new MemoryStream(Encoding.UTF8.GetBytes(body));
        context.Request.ContentLength = body.Length;
        foreach (var (name, value) in headers)
        {
            context.Request.Headers[name] = value;
        }

        return context;
    }

    private async Task<string> Seen(HttpContext context, DateTime? now = null)
    {
        if (await _report.Describe(context, now ?? Now) is { } line)
        {
            _report.Add(line, now ?? Now);
        }

        return _report.Read(now ?? Now).Text;
    }

    [Fact]
    public async Task Nothing_is_noted_until_it_is_started_or_after_fifteen_minutes()
    {
        Assert.Equal(string.Empty, await Seen(Request("GET", $"/Videos/{Item}/stream")));

        _report.Start(Now);
        Assert.True(_report.Read(Now.AddMinutes(14)).Recording);
        Assert.False(_report.Read(Now.AddMinutes(16)).Recording);
        Assert.Equal(string.Empty, await Seen(Request("GET", $"/Videos/{Item}/stream"), Now.AddMinutes(16)));
    }

    [Fact]
    public async Task Starting_again_forgets_what_was_noted()
    {
        _report.Start(Now);
        Assert.NotEqual(string.Empty, await Seen(Request("GET", $"/Videos/{Item}/stream")));
        _report.Start(Now);
        Assert.Equal(string.Empty, _report.Read(Now).Text);
    }

    [Fact]
    public async Task What_a_TV_asks_for_is_noted_without_anything_private()
    {
        _report.Start(Now);
        var text = await Seen(Request(
            "GET",
            $"/jellyfin/Videos/{Item}/stream.mkv",
            "?static=true&MediaSourceId=" + Item + "&api_key=SECRET&DeviceId=my-phone&SubtitleStreamIndex=3&Name=Private",
            string.Empty,
            ("User-Agent", "SomeTV/1.0"),
            ("Range", "bytes=0-"),
            ("Host", "jellyfin.example"),
            ("transferMode.dlna.org", "Streaming"),
            ("X-Forwarded-For", "192.0.2.7")));

        Assert.Contains("GET /Videos/[id]/stream.mkv", text);
        Assert.Contains("static=true", text);
        Assert.Contains("SubtitleStreamIndex=3", text);
        Assert.Contains("SomeTV/1.0", text);
        Assert.Contains("login in the link", text);
        Assert.Contains("DLNA", text);
        foreach (var secret in new[] { Item, "SECRET", "my-phone", "Private", "jellyfin.example", "192.0.2.7" })
        {
            Assert.DoesNotContain(secret, text);
        }
    }

    [Fact]
    public async Task The_app_is_named_but_not_the_device_or_its_login()
    {
        _report.Start(Now);
        var text = await Seen(Request(
            "GET", $"/Videos/{Item}/{Item}/Subtitles/3/0/Stream.srt", string.Empty, string.Empty,
            ("Authorization", "MediaBrowser Client=\"SenPlayer\", Device=\"Somebody's iPhone\", DeviceId=\"d1\", Version=\"5\", Token=\"SECRET\"")));

        Assert.Contains("/Videos/[id]/[id]/Subtitles/3/0/Stream.srt", text);
        Assert.Contains("SenPlayer", text);
        Assert.Contains("login in a header", text);
        Assert.DoesNotContain("Somebody", text);
        Assert.DoesNotContain("SECRET", text);
    }

    [Fact]
    public async Task The_chosen_subtitles_are_read_from_the_body_which_Jellyfin_still_gets()
    {
        _report.Start(Now);
        const string Body = "{\"ItemId\":\"" + Item + "\",\"SubtitleStreamIndex\":4,\"PlayMethod\":\"DirectPlay\",\"DeviceProfile\":{\"Name\":\"Private\"}}";
        var context = Request("POST", "/Sessions/Playing", string.Empty, Body);
        var text = await Seen(context);

        Assert.Contains("SubtitleStreamIndex=4", text);
        Assert.Contains("PlayMethod=DirectPlay", text);
        Assert.DoesNotContain("Private", text);
        Assert.Equal(Body, await new StreamReader(context.Request.Body).ReadToEndAsync());
    }

    [Theory]
    [InlineData("not json")]
    [InlineData("[1]")]
    [InlineData("")]
    public async Task An_odd_body_is_no_problem(string body)
    {
        _report.Start(Now);
        Assert.Contains("/Sessions/Playing", await Seen(Request("POST", "/Sessions/Playing", string.Empty, body)));
    }

    [Theory]
    [InlineData("/Users/AuthenticateByName")]
    [InlineData("/Items/" + Item)]
    [InlineData("/AllPlay/Casts/abc/master.m3u8")]
    [InlineData("/web/index.html")]
    public async Task Other_requests_are_not_noted(string path)
    {
        _report.Start(Now);
        Assert.Equal(string.Empty, await Seen(Request("GET", path)));
    }

    [Theory]
    [InlineData("/Items/" + Item + "/PlaybackInfo")]
    [InlineData("/Items/" + Item + "/Download")]
    [InlineData("/Items/" + Item + "/File")]
    [InlineData("/emby/videos/" + Item + "/original.mkv")]
    [InlineData("/Sessions/Playing/Progress")]
    public async Task Every_way_to_play_a_video_is_noted(string path)
    {
        _report.Start(Now);
        Assert.NotEqual(string.Empty, await Seen(Request("GET", path)));
    }

    [Fact]
    public async Task Text_in_a_path_that_could_be_a_name_is_left_out()
    {
        _report.Start(Now);
        Assert.DoesNotContain("Private", await Seen(Request("GET", $"/Videos/{Item}/My Private Film.mkv")));
    }

    [Fact]
    public async Task Repeats_are_counted_and_the_length_is_limited()
    {
        _report.Start(Now);
        await Seen(Request("GET", $"/Videos/{Item}/hls1/main/0.ts"));
        await Seen(Request("GET", $"/Videos/{Item}/hls1/main/1.ts"));
        var text = await Seen(Request("GET", $"/Videos/{Item}/hls1/main/2.ts"));
        Assert.Single(text.Trim().Split('\n'));
        Assert.Contains("3 times", text);

        for (var i = 0; i < 500; i++)
        {
            await Seen(Request("GET", $"/Videos/{Item}/stream", $"?AudioStreamIndex={i}"));
        }

        Assert.InRange(_report.Read(Now).Text.Split('\n').Length, 100, 201);
    }

    [Fact]
    public async Task The_answer_is_noted_when_it_starts_and_the_request_goes_on_unchanged()
    {
        _report.Start(DateTime.UtcNow);
        var app = new ApplicationBuilder(new Services());
        new ReportFilter(_report).Configure(next => next.Run(context =>
        {
            context.Response.StatusCode = 206;
            context.Response.ContentType = "video/x-matroska";
            return ((Starting)context.Features.Get<IHttpResponseFeature>()!).Begin();
        }))(app);

        var context = Request("GET", $"/Videos/{Item}/stream");
        context.Features.Set<IHttpResponseFeature>(new Starting());
        await app.Build()(context);

        Assert.Equal(206, context.Response.StatusCode);
        Assert.Contains("-> 206 video/x-matroska", _report.Read(DateTime.UtcNow).Text);
    }

    private sealed class Services : IServiceProvider
    {
        public object? GetService(Type serviceType) => null;
    }

    /// <summary>Real servers tell when an answer starts; the stand-in in DefaultHttpContext doesn't.</summary>
    private sealed class Starting : HttpResponseFeature
    {
        private readonly List<Func<Task>> _callbacks = [];

        public override void OnStarting(Func<object, Task> callback, object state) => _callbacks.Add(() => callback(state));

        public async Task Begin()
        {
            foreach (var callback in _callbacks)
            {
                await callback();
            }
        }
    }
}
