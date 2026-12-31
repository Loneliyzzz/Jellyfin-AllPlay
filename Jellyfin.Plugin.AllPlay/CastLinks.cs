using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace Jellyfin.Plugin.AllPlay;

/// <summary>
/// Temporary links for TVs. Jellyfin's own links to converted video contain the user's access token, which must not
/// reach a TV in, say, a hotel. These stand for one video each, and stop working by themselves.
/// </summary>
public sealed partial class CastLinks
{
    private static readonly TimeSpan _lifetime = TimeSpan.FromHours(12);
    private readonly ConcurrentDictionary<string, Cast> _casts = new();

    /// <summary>Makes a link for a TranscodingUrl from Jellyfin.</summary>
    /// <returns>Its ID, or null if the URL is anything else.</returns>
    public string? Create(string transcodingUrl, DateTime now)
    {
        foreach (var old in _casts.Where(c => c.Value.Expires <= now))
        {
            _casts.TryRemove(old);
        }

        var match = TranscodingUrl().Match(transcodingUrl);
        if (!match.Success || !match.Groups[2].Value.Split('&').Any(IsKey))
        {
            return null;
        }

        var id = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
        _casts[id] = new Cast(match.Groups[1].Value, match.Groups[2].Value, now + _lifetime);
        return id;
    }

    public Cast? Find(string id, DateTime now) =>
        _casts.TryGetValue(id, out var cast) && cast.Expires > now ? cast : null;

    public void Remove(string id) => _casts.TryRemove(id, out _);

    /// <summary>Takes the token, and all else the TV has no need for, out of a playlist.</summary>
    public static string Clean(string playlist)
    {
        var lines = playlist.Replace("\r", string.Empty, StringComparison.Ordinal).Split('\n')
            // These name further files, such as preview pictures, which aren't served.
            .Where(line => !(line.StartsWith('#') && line.Contains("URI=", StringComparison.Ordinal)))
            .Select(line =>
            {
                var parts = line.Split('?', 2);
                if (line.StartsWith('#') || parts.Length == 1)
                {
                    return line;
                }

                var kept = string.Join('&', parts[1].Split('&').Where(p =>
                    p.StartsWith("runtimeTicks=", StringComparison.Ordinal) || p.StartsWith("actualSegmentLengthTicks=", StringComparison.Ordinal)));
                return kept.Length == 0 ? parts[0] : parts[0] + "?" + kept;
            });
        return string.Join('\n', lines);
    }

    private static bool IsKey(string parameter) =>
        parameter.StartsWith("ApiKey=", StringComparison.OrdinalIgnoreCase) && parameter.Length > "ApiKey=".Length;

    [GeneratedRegex(@"\A(/videos/[0-9a-fA-F-]{32,36})/master\.m3u8\?([^#\s]+)\z", RegexOptions.IgnoreCase)]
    private static partial Regex TranscodingUrl();

    [GeneratedRegex(@"\A(master\.m3u8|main\.m3u8|hls1/[A-Za-z0-9_-]+/-?[0-9]+\.ts)\z")]
    private static partial Regex Servable();

    public sealed record Cast(string Video, string Query, DateTime Expires)
    {
        /// <summary>Where Jellyfin itself has what the TV asked for, or null if the TV has no business with it.</summary>
        public string? Upstream(string path, long? runtimeTicks, long? actualSegmentLengthTicks)
        {
            if (!Servable().IsMatch(path))
            {
                return null;
            }

            var url = $"{Video}/{path}?{Query}";
            url += runtimeTicks is null ? string.Empty : $"&runtimeTicks={runtimeTicks}";
            return url + (actualSegmentLengthTicks is null ? string.Empty : $"&actualSegmentLengthTicks={actualSegmentLengthTicks}");
        }
    }
}
