using MediaBrowser.Common.Api;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Jellyfin.Plugin.AllPlay;

/// <summary>Used by the plugin's page in the dashboard.</summary>
[ApiController]
[Route("AllPlay/Report")]
[Authorize(Policy = Policies.RequiresElevation)]
public class ReportController(CastReport report) : ControllerBase
{
    [HttpGet]
    public CastReport.Reading Get() => report.Read(DateTime.UtcNow);

    [HttpPost]
    public CastReport.Reading Start()
    {
        report.Start(DateTime.UtcNow);
        return report.Read(DateTime.UtcNow);
    }
}
