using System.Net;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.WebUtilities;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Options;
using Microsoft.IdentityModel.Protocols;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;

namespace Bindery.Host.Tests;

/// <summary>
/// What keeps the home-screen app usable: a session that outlives the app being closed, and
/// a way back to sign-in when it does end.
/// </summary>
public sealed partial class InstalledAppSessionTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "bindery-tests", Guid.NewGuid().ToString("N"));
    private readonly WebApplicationFactory<Program> _factory;
    private readonly HttpClient _client;

    public InstalledAppSessionTests()
    {
        Directory.CreateDirectory(Path.Combine(_root, "library"));
        Directory.CreateDirectory(Path.Combine(_root, "data"));

        _factory = new WebApplicationFactory<Program>().WithWebHostBuilder(host =>
        {
            host.UseSetting("ENVIRONMENT", Environments.Development);
            host.UseSetting("Bindery:Auth:Mode", "Oidc");
            host.UseSetting("Bindery:Auth:Authority", "https://auth.invalid/application/o/bindery/");
            host.UseSetting("Bindery:Auth:ClientId", "test-client");
            host.UseSetting("Bindery:Auth:ClientSecret", "test-secret");
            host.UseSetting("Bindery:DataPath", Path.Combine(_root, "data"));
            host.UseSetting("Bindery:LibraryPath", Path.Combine(_root, "library"));
            host.UseSetting("Bindery:Plugins:Token", "test-token");
        });

        _client = _factory.CreateClient(new WebApplicationFactoryClientOptions { AllowAutoRedirect = false });
    }

    public void Dispose()
    {
        _client.Dispose();
        _factory.Dispose();

        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch (IOException)
        {
            // A temp directory that outlives the test run is not worth failing it over.
        }
    }

    [Fact]
    public async Task Signing_in_asks_for_a_session_that_outlives_the_app_being_closed()
    {
        var oidc = _factory.Services.GetRequiredService<IOptionsMonitor<OpenIdConnectOptions>>()
            .Get(OpenIdConnectDefaults.AuthenticationScheme);
        oidc.ConfigurationManager = new StaticConfigurationManager<OpenIdConnectConfiguration>(
            new() { AuthorizationEndpoint = "https://auth.invalid/authorize" });

        var page = await _client.GetStringAsync("/signin");
        using var response = await _client.PostAsync("/signin", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["__RequestVerificationToken"] = AntiforgeryField().Match(page).Groups[1].Value,
            ["returnUrl"] = "/library"
        }));

        Assert.Equal(HttpStatusCode.Found, response.StatusCode);
        var state = QueryHelpers.ParseQuery(response.Headers.Location!.Query)["state"].ToString();
        var properties = oidc.StateDataFormat.Unprotect(state)!;
        Assert.True(properties.IsPersistent);
        Assert.Equal("/library", properties.RedirectUri);
    }

    [Theory]
    [InlineData("http://localhost/Downloads?page=2", "/signin?ReturnUrl=%2FDownloads%3Fpage%3D2")]
    [InlineData(null, "/signin?ReturnUrl=%2F")]
    public async Task A_live_fragment_without_a_session_sends_the_page_to_sign_in(string? current, string expected)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/Downloads?handler=Rows");
        request.Headers.Add("HX-Request", "true");
        if (current is not null)
        {
            request.Headers.Add("HX-Current-URL", current);
        }

        using var response = await _client.SendAsync(request);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Null(response.Headers.Location);
        Assert.Equal(expected, Assert.Single(response.Headers.GetValues("HX-Redirect")));
    }

    [Fact]
    public async Task The_manifest_is_asked_for_with_the_session_a_sign_in_proxy_needs()
    {
        var html = await _client.GetStringAsync("/signin");
        Assert.Matches("<link rel=\"manifest\"[^>]*crossorigin=\"use-credentials\"", html);
        Assert.Contains("<meta name=\"apple-mobile-web-app-capable\" content=\"yes\"", html);
    }

    [GeneratedRegex("name=\"__RequestVerificationToken\"[^>]*value=\"([^\"]+)\"")]
    private static partial Regex AntiforgeryField();
}
