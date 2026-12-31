using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;

namespace Jellyfin.Plugin.AllPlay;

/// <summary>
/// Notes how apps and TVs ask for videos, to find out what an app gives a TV when it casts. It only does so for a
/// while after being started, only in memory, and leaves out logins, addresses, and which video it was.
/// </summary>
public sealed partial class CastReport
{
    private const int MaxLines = 200;
    private const int MaxBody = 1024 * 1024;
    private static readonly TimeSpan _duration = TimeSpan.FromMinutes(15);

    // What is safe to show the value of. Of anything else, only the name is noted.
    private static readonly HashSet<string> _shown = new(StringComparer.OrdinalIgnoreCase)
    {
        "static", "container", "segmentContainer", "context", "videoCodec", "audioCodec", "subtitleCodec", "subtitleMethod",
        "subtitleStreamIndex", "audioStreamIndex", "startTimeTicks", "transcodeReasons", "playMethod", "eventName",
        "enableDirectPlay", "enableDirectStream", "enableTranscoding", "alwaysBurnInSubtitleWhenTranscoding"
    };

    private readonly Lock _lock = new();
    private readonly List<Line> _lines = [];
    private DateTime _started = DateTime.MinValue;

    public sealed record Reading(bool Recording, string Text);

    public void Start(DateTime now)
    {
        lock (_lock)
        {
            _lines.Clear();
            _started = now;
        }
    }

    public Reading Read(DateTime now)
    {
        lock (_lock)
        {
            return new(Recording(now), string.Join('\n', _lines.Select(l =>
                l.After.ToString(@"mm\:ss", CultureInfo.InvariantCulture) + " " + l.Text + (l.Count > 1 ? $" ({l.Count} times)" : string.Empty))));
        }
    }

    /// <summary>Puts a request into words, or returns null if it is of no interest or nothing is being noted.</summary>
    public async Task<string?> Describe(HttpContext context, DateTime now)
    {
        lock (_lock)
        {
            if (!Recording(now))
            {
                return null;
            }
        }

        var request = context.Request;
        var match = Playing().Match(request.Path.Value ?? string.Empty);
        if (!match.Success)
        {
            return null;
        }

        var parts = new List<string> { Plain(request.Method, 10), Path(match.Value) };
        parts.AddRange(request.Query.Select(q => Setting(q.Key, q.Value.ToString())));
        parts.AddRange(await FromBody(request).ConfigureAwait(false));

        var login = request.Headers["Authorization"].ToString() + request.Headers["X-Emby-Authorization"];
        parts.Add("| app: " + Plain(ClientName().Match(login).Groups[1].Value, 40) + " " + Plain(request.Headers.UserAgent.ToString(), 100));
        parts.Add("| " + Login(request, login));
        if (request.Headers.Range.Count > 0)
        {
            parts.Add(request.Headers.Range.ToString().StartsWith("bytes=0-", StringComparison.Ordinal) ? "| from the start" : "| from further on");
        }

        if (request.Headers.Keys.Any(k => k.EndsWith(".dlna.org", StringComparison.OrdinalIgnoreCase)))
        {
            parts.Add("| DLNA");
        }

        return string.Join(' ', parts);
    }

    public void Add(string text, DateTime now)
    {
        lock (_lock)
        {
            if (_lines.Find(l => l.Text == text) is { } same)
            {
                same.Count++;
            }
            else if (_lines.Count < MaxLines && Recording(now))
            {
                _lines.Add(new Line(text, now - _started));
            }
        }
    }

    private static string Path(string path) => string.Join('/', path.Split('/').Select(part =>
        Id().IsMatch(part) ? "[id]"
        : Segment().IsMatch(part) ? "[n]" + part[part.IndexOf('.', StringComparison.Ordinal)..]
        : KnownPart().IsMatch(part) ? part
        : "[other]"));

    private static string Setting(string name, string value) =>
        !Word().IsMatch(name) ? "[other]"
        : !_shown.Contains(name) ? name
        : Word().IsMatch(value) ? $"{name}={value}"
        : name + (value.Length == 0 ? "=nothing" : "=[other]");

    private static async Task<IEnumerable<string>> FromBody(HttpRequest request)
    {
        if (request.ContentLength is not (> 0 and <= MaxBody))
        {
            return [];
        }

        request.EnableBuffering();
        try
        {
            using var json = await JsonDocument.ParseAsync(request.Body, default, request.HttpContext.RequestAborted).ConfigureAwait(false);
            return json.RootElement.ValueKind != JsonValueKind.Object
                ? []
                : json.RootElement.EnumerateObject().Where(p => _shown.Contains(p.Name)).Select(p => Setting(p.Name, p.Value.ToString())).ToList();
        }
        catch (JsonException)
        {
            return [];
        }
        finally
        {
            request.Body.Position = 0;
        }
    }

    private static string Login(HttpRequest request, string login)
    {
        if (request.Query.Keys.Any(k => k.Equals("ApiKey", StringComparison.OrdinalIgnoreCase) || k.Equals("api_key", StringComparison.OrdinalIgnoreCase)))
        {
            return "login in the link";
        }

        return login.Contains("Token=\"", StringComparison.OrdinalIgnoreCase)
            || request.Headers.ContainsKey("X-Emby-Token")
            || request.Headers.ContainsKey("X-MediaBrowser-Token") ? "login in a header" : "no login";
    }

    private static string Plain(string text, int length)
    {
        var plain = string.Concat(text.Where(c => c is >= ' ' and <= '~'));
        return plain.Length > length ? plain[..length] : plain;
    }

    private bool Recording(DateTime now) => now - _started <= _duration;

    [GeneratedRegex(@"/(videos/.+|items/[^/]+/(playbackinfo|download|file)|sessions/playing(/.*)?)\z", RegexOptions.IgnoreCase)]
    private static partial Regex Playing();

    [GeneratedRegex(@"\A([0-9a-f]{32}|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})\z", RegexOptions.IgnoreCase)]
    private static partial Regex Id();

    [GeneratedRegex(@"\A-?[0-9]+\.[a-z0-9]{2,4}\z", RegexOptions.IgnoreCase)]
    private static partial Regex Segment();

    [GeneratedRegex(@"\A([0-9]{0,20}|videos|items|sessions|playing|progress|stopped|ping|playbackinfo|download|file|subtitles|attachments|hls|hls1|main|trickplay|additionalparts|activeencodings|(stream|original|master|main|live|subtitles)(\.[a-z0-9]{2,5})?)\z", RegexOptions.IgnoreCase)]
    private static partial Regex KnownPart();

    [GeneratedRegex(@"\A[A-Za-z0-9_.,-]{1,60}\z")]
    private static partial Regex Word();

    [GeneratedRegex("Client=\"([^\"]*)\"", RegexOptions.IgnoreCase)]
    private static partial Regex ClientName();

    private sealed class Line(string text, TimeSpan after)
    {
        public string Text => text;

        public TimeSpan After => after;

        public int Count { get; set; } = 1;
    }
}

/// <summary>Shows the report every request, and how it was answered, without changing either.</summary>
public sealed class ReportFilter(CastReport report) : IStartupFilter
{
    public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next) => app =>
    {
        app.Use(async (HttpContext context, RequestDelegate rest) =>
        {
            var line = await report.Describe(context, DateTime.UtcNow).ConfigureAwait(false);
            if (line is not null)
            {
                // Noted as the answer starts, because a video can take hours to finish.
                context.Response.OnStarting(() =>
                {
                    report.Add($"{line} -> {context.Response.StatusCode} {context.Response.ContentType}".TrimEnd(), DateTime.UtcNow);
                    return Task.CompletedTask;
                });
            }

            await rest(context).ConfigureAwait(false);
        });
        next(app);
    };
}
