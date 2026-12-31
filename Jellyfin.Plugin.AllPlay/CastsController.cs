using System.Net.Mime;
using MediaBrowser.Common.Net;
using MediaBrowser.Controller;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Jellyfin.Plugin.AllPlay;

[ApiController]
[Route("AllPlay/Casts")]
public class CastsController(CastLinks links, IHttpClientFactory clients, IServerApplicationHost server) : ControllerBase
{
    public record NewCast(string Url);

    [HttpPost]
    [Authorize]
    public ActionResult Create([FromBody] NewCast cast)
    {
        var id = links.Create(cast.Url, DateTime.UtcNow);
        return id is null ? BadRequest() : Ok(new { Path = $"/AllPlay/Casts/{id}/master.m3u8" });
    }

    // Knowing the ID is what gives access, here as below.
    [HttpDelete("{id}")]
    [Authorize]
    public ActionResult Remove(string id)
    {
        links.Remove(id);
        return NoContent();
    }

    /// <summary>What the TV asks for. It has no login.</summary>
    [HttpGet("{id}/{**path}")]
    [HttpHead("{id}/{**path}")]
    [AllowAnonymous]
    public async Task<ActionResult> Get(string id, string path, [FromQuery] long? runtimeTicks, [FromQuery] long? actualSegmentLengthTicks)
    {
        var upstream = links.Find(id, DateTime.UtcNow)?.Upstream(path, runtimeTicks, actualSegmentLengthTicks);
        if (upstream is null)
        {
            return NotFound();
        }

        var isPlaylist = path.EndsWith(".m3u8", StringComparison.Ordinal);
        if (HttpMethods.IsHead(Request.Method) && !isPlaylist)
        {
            // Making the segment only to throw it away would hold up the real request.
            Response.ContentType = "video/mp2t";
            return new EmptyResult();
        }

        var address = server.GetApiUrlForLocalAccess(allowHttps: false).TrimEnd('/') + upstream;
        using var response = await clients.CreateClient(NamedClient.Default)
            .GetAsync(address, HttpCompletionOption.ResponseHeadersRead, HttpContext.RequestAborted).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            return StatusCode((int)response.StatusCode);
        }

        if (isPlaylist)
        {
            var text = await response.Content.ReadAsStringAsync(HttpContext.RequestAborted).ConfigureAwait(false);
            return Content(CastLinks.Clean(text), "application/vnd.apple.mpegurl");
        }

        Response.ContentType = response.Content.Headers.ContentType?.ToString() ?? MediaTypeNames.Application.Octet;
        Response.ContentLength = response.Content.Headers.ContentLength;
        await response.Content.CopyToAsync(Response.Body, HttpContext.RequestAborted).ConfigureAwait(false);
        return new EmptyResult();
    }
}
