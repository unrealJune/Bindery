using Bindery.Host.Catalog;
using Bindery.Host.Circulation;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Bindery.Host.Downloads;
using Bindery.Host.Endpoints;
using Bindery.Host.Highlights;
using Bindery.Host.Library;
using Bindery.Host.Notifications;
using Bindery.Host.Push;
using Bindery.Host.Opds;
using Bindery.Host.Plugins;
using Bindery.Host.Readwise;
using Bindery.Host.Security;
using Bindery.Host.Ui;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.HttpOverrides;
using Microsoft.AspNetCore.Mvc.ApplicationModels;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;

var builder = WebApplication.CreateBuilder(args);

builder.Services
    .AddOptions<BinderyOptions>()
    .Bind(builder.Configuration.GetSection(BinderyOptions.SectionName))
    .ValidateOnStart();

var options = builder.Configuration.GetSection(BinderyOptions.SectionName).Get<BinderyOptions>() ?? new BinderyOptions();

Directory.CreateDirectory(options.DataPath);
Directory.CreateDirectory(options.LibraryPath);

// ---------------------------------------------------------------- storage

builder.Services.AddDbContext<BinderyDbContext>(db =>
    db.UseSqlite($"Data Source={Path.Combine(options.DataPath, "bindery.db")}"));

// Keys on the data volume, not in memory: losing them means every stored plugin secret
// becomes unrecoverable and every session is invalidated on restart. With a key-protection
// certificate (a Kubernetes Secret) they are sealed too, so the volume alone decrypts nothing.
var keyDirectory = new DirectoryInfo(Path.Combine(options.DataPath, "keys"));
var keyCertificate = KeyRingProtection.Load(options.KeyProtection);
var keyRing = builder.Services
    .AddDataProtection()
    .PersistKeysToFileSystem(keyDirectory)
    .SetApplicationName("Bindery");

if (keyCertificate is not null)
{
    keyRing.ProtectKeysWithCertificate(keyCertificate).UnprotectKeysWithAnyCertificate(keyCertificate);
}

// ---------------------------------------------------------------- plugins

builder.Services.AddHttpClient(PluginClient.RequestClient, http =>
{
    http.Timeout = TimeSpan.FromSeconds(60);
    http.DefaultRequestHeaders.UserAgent.ParseAdd($"Bindery/{ThisAssembly.Version}");
});

// A separate client with no overall timeout: a download legitimately runs for minutes, and
// its liveness is enforced by the per-event idle timeout instead.
builder.Services.AddHttpClient(PluginClient.StreamClient, http =>
{
    http.Timeout = Timeout.InfiniteTimeSpan;
    http.DefaultRequestHeaders.UserAgent.ParseAdd($"Bindery/{ThisAssembly.Version}");
});

builder.Services.AddSingleton<PluginNotifyTokens>();
builder.Services.AddSingleton<PluginPseudonyms>();
builder.Services.AddSingleton<PluginClient>();
builder.Services.AddSingleton<PluginRegistry>();
builder.Services.AddSingleton<PluginResolver>();
builder.Services.AddHostedService<PluginRefreshService>();

builder.Services.AddScoped<PluginSettingsStore>();
builder.Services.AddScoped<PluginActionService>();

// ---------------------------------------------------------------- library and downloads

builder.Services.AddSingleton<LibraryStore>();
builder.Services.AddSingleton<DownloadQueue>();
builder.Services.AddScoped<CatalogService>();
builder.Services.AddScoped<ClientShelf>();
builder.Services.AddScoped<ReadProgressService>();
builder.Services.AddSingleton<HighlightStore>();
builder.Services.AddSingleton<HistoryStore>();
builder.Services.AddScoped<HighlightService>();
builder.Services.AddScoped<DownloadService>();
builder.Services.AddScoped<UpdateHealth>();
builder.Services.AddScoped<DownloadRunner>();
builder.Services.AddScoped<BookIndexer>();
builder.Services.AddScoped<LibraryScanner>();
builder.Services.AddScoped<LibraryWriter>();
builder.Services.AddScoped<ShelfService>();
builder.Services.AddScoped<BookSources>();
builder.Services.AddScoped<SupplementSetup>();
builder.Services.AddHostedService<DownloadWorker>();
builder.Services.AddHostedService<UpdateScheduler>();

// ---------------------------------------------------------------- circulation and notifications

builder.Services.AddScoped<CirculationAccountStore>();
builder.Services.AddScoped<CirculationService>();
builder.Services.AddHostedService<CirculationSyncWorker>();

builder.Services.AddHttpClient(ReadwiseClient.ClientName, (services, http) =>
    {
        http.BaseAddress = new Uri(services.GetRequiredService<IOptions<BinderyOptions>>().Value.Readwise.BaseUrl.TrimEnd('/') + "/");
        http.Timeout = TimeSpan.FromSeconds(30);
        http.DefaultRequestHeaders.UserAgent.ParseAdd($"Bindery/{ThisAssembly.Version}");
    })
    // The token goes to Readwise and nowhere it might redirect to, and never into a log.
    .ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler { AllowAutoRedirect = false })
    .RedactLoggedHeaders(["Authorization"]);
builder.Services.AddSingleton<ReadwiseClient>();
builder.Services.AddScoped<ReadwiseService>();
builder.Services.AddHostedService<ReadwiseWorker>();

// Apple's push service speaks HTTP/2 only, and one connection is meant to be kept open.
builder.Services.AddHttpClient(ApnsClient.ClientName, http => http.Timeout = TimeSpan.FromSeconds(20))
    .ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        PooledConnectionIdleTimeout = TimeSpan.FromMinutes(30)
    })
    // Its request lines end in a device token and carry the provider token. ApnsClient
    // logs the outcome instead.
    .RemoveAllLoggers();
builder.Services.TryAddSingleton(TimeProvider.System);
builder.Services.AddSingleton<ApnsClient>();
builder.Services.AddScoped<DevicePushService>();

builder.Services.AddScoped<NotificationService>();
builder.Services.AddSingleton<INotificationChannel, EmailChannel>();
// A singleton as well as a hosted service, so the outbox can be drained on demand.
builder.Services.AddSingleton<NotificationWorker>();
builder.Services.AddHostedService(services => services.GetRequiredService<NotificationWorker>());

// ---------------------------------------------------------------- web

builder.Services.AddBinderyAuth(options);
builder.Services.AddScoped<FeedTokenService>();
builder.Services.AddSingleton<FragmentSanitizer>();
builder.Services.AddScoped<PluginUiProxy>();
builder.Services.AddSingleton<SourceLabels>();

builder.Services.AddRazorPages(razor =>
{
    razor.Conventions.AuthorizeFolder("/", AuthPolicies.UseUi);
    razor.Conventions.AllowAnonymousToPage("/Signin");
    razor.Conventions.AllowAnonymousToPage("/Denied");
    razor.Conventions.AllowAnonymousToPage("/Error");
    // The settings hub was the Plugins page; keep the old address working, but never
    // generate links to it.
    razor.Conventions.AddPageRouteModelConvention("/Settings", page => page.Selectors.Add(new SelectorModel
    {
        AttributeRouteModel = new AttributeRouteModel { Template = "plugins", SuppressLinkGeneration = true }
    }));
    razor.Conventions.AddPageRouteModelConvention("/Borrow", page => page.Selectors.Add(new SelectorModel
    {
        AttributeRouteModel = new AttributeRouteModel { Template = "borrow", SuppressLinkGeneration = true }
    }));
});

builder.Services.AddAntiforgery(antiforgery =>
{
    // Named explicitly because plugin fragments are wrapped in a container that carries
    // this header for them — see docs/PLUGIN-UI.md, rule 4.
    antiforgery.HeaderName = "X-CSRF-TOKEN";
    antiforgery.Cookie.Name = "bindery.antiforgery";
    antiforgery.Cookie.SameSite = SameSiteMode.Strict;
});

builder.Services.AddResponseCompression();

// An EPUB is bigger than Kestrel's 30 MB default allows once it carries art, and a limit
// the server enforces below the configured one would only fail uploads confusingly.
builder.WebHost.ConfigureKestrel(kestrel => kestrel.Limits.MaxRequestBodySize = options.Uploads.MaxBytes);
builder.Services.Configure<FormOptions>(form =>
{
    form.MultipartBodyLengthLimit = options.Uploads.MaxBytes;
    form.MultipartHeadersLengthLimit = 32 * 1024;
});

builder.Services.Configure<ForwardedHeadersOptions>(forwarded =>
{
    forwarded.ForwardedHeaders = ForwardedHeaders.XForwardedFor | ForwardedHeaders.XForwardedProto | ForwardedHeaders.XForwardedHost;
    // Bindery sits behind an ingress it does not know the address of. Restricting this is
    // the deployment's job, via the chart's trustedProxies value.
    forwarded.KnownIPNetworks.Clear();
    forwarded.KnownProxies.Clear();
});

var app = builder.Build();

// ---------------------------------------------------------------- pipeline

app.UseForwardedHeaders();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/error");
}

app.UseResponseCompression();
app.UseStaticFiles();
app.UseSecurityHeaders(options);
app.UseRouting();
app.UseAuthentication();
app.UseAuthorization();

app.MapRazorPages();
app.MapOpds();
app.MapApi();
app.MapClientApi();
app.MapPluginNotify();
app.MapPluginUi();

app.MapGet("/healthz", () => Results.Json(new { status = "ok", version = ThisAssembly.Version }))
   .AllowAnonymous();

app.MapGet("/readyz", async (BinderyDbContext db, CancellationToken ct) =>
        await db.Database.CanConnectAsync(ct) ? Results.Ok() : Results.StatusCode(503))
   .AllowAnonymous();

// ---------------------------------------------------------------- start

using (var scope = app.Services.CreateScope())
{
    if (keyCertificate is not null)
    {
        var sealedKeys = KeyRingProtection.SealExistingKeys(
            keyDirectory, keyCertificate, "Bindery", app.Services.GetRequiredService<ILoggerFactory>());

        if (sealedKeys > 0)
        {
            app.Logger.LogInformation("sealed {Count} data-protection key(s) that were stored unencrypted", sealedKeys);
        }
    }
    else if (KeyRingProtection.HasSealedKeys(keyDirectory))
    {
        app.Logger.LogError(
            "some data-protection keys are sealed with a key-protection certificate, but none is configured: stored " +
            "library PINs and plugin passwords protected by them cannot be read. Mount the certificate again " +
            "(Bindery:KeyProtection / the chart's bindery.keyProtection)");
    }
    else if (KeyRingProtection.HasUnsealedKeys(keyDirectory))
    {
        app.Logger.LogWarning(
            "data-protection keys — which decrypt stored library PINs and plugin passwords — are stored unencrypted " +
            "on the data volume; set Bindery:KeyProtection (the chart's bindery.keyProtection) to seal them");
    }

    var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
    await db.Database.MigrateAsync();
    await BookSources.BackfillAsync(db, CancellationToken.None);

    scope.ServiceProvider.GetRequiredService<LibraryStore>().EnsureRoot();

    // Books from before shelves existed go to the earliest person seen. A no-op once done,
    // and on a fresh install with nobody yet — the first sign-in does it then.
    await scope.ServiceProvider.GetRequiredService<ShelfService>().AdoptOrphansAsync(CancellationToken.None);
}

if (options.Auth.Mode == AuthMode.None)
{
    app.Logger.LogWarning(
        "Auth:Mode is None. Every request is treated as an authenticated local developer, " +
        "the catalog is open to anyone who can reach this port, and stored plugin secrets " +
        "are readable through the UI. Never run this outside your own machine.");
}

app.Logger.LogInformation(
    "Bindery {Version} serving library {Library} with {Plugins} configured plugin(s)",
    ThisAssembly.Version,
    options.LibraryPath,
    options.Plugins.Registry.Count(entry => entry.Enabled));

await app.RunAsync();

/// <summary>Exposed so the integration tests can build a host from this exact pipeline.</summary>
public partial class Program;

internal static class ThisAssembly
{
    public static string Version { get; } =
        typeof(ThisAssembly).Assembly.GetName().Version?.ToString(3) ?? "0.0.0";
}
