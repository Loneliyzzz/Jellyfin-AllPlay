using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;

namespace Jellyfin.Plugin.AllPlay;

public class Plugin(IApplicationPaths applicationPaths, IXmlSerializer xmlSerializer)
    : BasePlugin<BasePluginConfiguration>(applicationPaths, xmlSerializer), IHasWebPages
{
    public override string Name => "AllPlay";

    public override Guid Id => Guid.Parse("b0c5d1f7-3e0a-4c0e-9d5b-6a1f0e7a42c9");

    public override string Description => "Gives TVs temporary links to converted video, without your login in them.";

    public IEnumerable<PluginPageInfo> GetPages() =>
        [new PluginPageInfo { Name = Name, EmbeddedResourcePath = "Jellyfin.Plugin.AllPlay.report.html" }];
}

public class PluginServiceRegistrator : IPluginServiceRegistrator
{
    public void RegisterServices(IServiceCollection serviceCollection, IServerApplicationHost applicationHost) =>
        serviceCollection.AddSingleton<CastLinks>().AddSingleton<CastReport>().AddSingleton<IStartupFilter, ReportFilter>();
}
