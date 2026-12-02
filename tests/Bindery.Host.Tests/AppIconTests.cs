using System.Buffers.Binary;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Hosting;

namespace Bindery.Host.Tests;

/// <summary>
/// The favicon, the home-screen icon, and the web app manifest that names them.
/// </summary>
/// <remarks>
/// The host runs in <c>Auth:Mode=Oidc</c> with nobody signed in, because that is how these
/// are fetched: browsers request the manifest without cookies, and iOS and tab bars fetch
/// icons outside the session. An icon behind sign-in is a 302 to an HTML page, which the
/// browser discards — and the installed app silently gets a screenshot for an icon.
/// </remarks>
public sealed partial class AppIconTests : IAsyncLifetime
{
    private WebApplicationFactory<Program>? _factory;
    private string _root = string.Empty;

    private HttpClient Client { get; set; } = default!;

    public Task InitializeAsync()
    {
        _root = Path.Combine(Path.GetTempPath(), "bindery-tests", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(Path.Combine(_root, "library"));
        Directory.CreateDirectory(Path.Combine(_root, "data"));

        var settings = new Dictionary<string, string?>
        {
            ["Bindery:Auth:Mode"] = "Oidc",
            // Never contacted; see CatalogChallengeTests.
            ["Bindery:Auth:Authority"] = "https://auth.invalid/application/o/bindery/",
            ["Bindery:Auth:ClientId"] = "test-client",
            ["Bindery:Auth:ClientSecret"] = "test-secret",
            ["Bindery:DataPath"] = Path.Combine(_root, "data"),
            ["Bindery:LibraryPath"] = Path.Combine(_root, "library"),
            ["Bindery:Plugins:Token"] = "test-token"
        };

        _factory = new WebApplicationFactory<Program>().WithWebHostBuilder(host =>
        {
            host.UseSetting("ENVIRONMENT", Environments.Development);

            foreach (var (key, value) in settings)
            {
                host.UseSetting(key, value);
            }
        });

        Client = _factory.CreateClient(new WebApplicationFactoryClientOptions { AllowAutoRedirect = false });
        return Task.CompletedTask;
    }

    public async Task DisposeAsync()
    {
        Client?.Dispose();

        if (_factory is not null)
        {
            await _factory.DisposeAsync();
        }

        try
        {
            if (Directory.Exists(_root))
            {
                Directory.Delete(_root, recursive: true);
            }
        }
        catch (IOException)
        {
            // A temp directory that outlives the test run is not worth failing it over.
        }
    }

    [Fact]
    public async Task Every_page_links_icons_that_load_without_signing_in()
    {
        // The sign-in page is the one page anyone can reach, and it shares the layout.
        var html = await Client.GetStringAsync("/signin");

        var links = LinkTag().Matches(html)
            .Select(tag => (Rel: Attribute(tag.Value, "rel"), Href: Attribute(tag.Value, "href")))
            .Where(link => link.Rel is "icon" or "apple-touch-icon" or "manifest")
            .ToList();

        Assert.Equal(2, links.Count(link => link.Rel == "icon"));
        Assert.Single(links, link => link.Rel == "apple-touch-icon");
        Assert.Single(links, link => link.Rel == "manifest");

        foreach (var (rel, href) in links)
        {
            using var response = await Client.GetAsync(href);

            Assert.True(response.StatusCode == HttpStatusCode.OK, $"{rel} {href} answered {(int)response.StatusCode}");

            var type = response.Content.Headers.ContentType?.MediaType ?? string.Empty;
            if (rel == "manifest")
            {
                Assert.Equal("application/manifest+json", type);
            }
            else
            {
                Assert.StartsWith("image/", type);
            }
        }
    }

    [Fact]
    public async Task The_manifest_names_installable_icons_of_the_sizes_it_claims()
    {
        using var manifest = JsonDocument.Parse(await Client.GetStringAsync("/manifest.webmanifest"));
        var root = manifest.RootElement;

        Assert.Equal("standalone", root.GetProperty("display").GetString());
        Assert.Equal("/", root.GetProperty("start_url").GetString());

        var icons = root.GetProperty("icons").EnumerateArray().ToList();

        // What Chrome requires to install, and what Android needs to fill its mask.
        Assert.Contains(icons, icon => icon.GetProperty("sizes").GetString() == "192x192");
        Assert.Contains(icons, icon => icon.GetProperty("sizes").GetString() == "512x512");
        Assert.Contains(icons, icon => icon.GetProperty("purpose").GetString() == "maskable");

        foreach (var icon in icons)
        {
            var src = icon.GetProperty("src").GetString()!;
            using var response = await Client.GetAsync(src);

            Assert.True(response.StatusCode == HttpStatusCode.OK, $"{src} answered {(int)response.StatusCode}");
            Assert.Equal("image/png", response.Content.Headers.ContentType?.MediaType);

            // A browser drops an icon whose pixels disagree with its declared size.
            var png = await response.Content.ReadAsByteArrayAsync();
            var width = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(16, 4));
            var height = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(20, 4));
            Assert.Equal(icon.GetProperty("sizes").GetString(), $"{width}x{height}");
        }
    }

    [Theory]
    [InlineData("/favicon.ico")]
    [InlineData("/apple-touch-icon.png")]
    public async Task Icons_at_conventional_addresses_load_without_signing_in(string path)
    {
        // Asked for by address, with no page to read a <link> from: a feed opened in a tab,
        // or Safari probing for a bookmark icon.
        using var response = await Client.GetAsync(path);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.StartsWith("image/", response.Content.Headers.ContentType?.MediaType ?? string.Empty);
    }

    private static string Attribute(string tag, string name) =>
        Regex.Match(tag, $"\\s{name}=\"([^\"]*)\"").Groups[1].Value;

    [GeneratedRegex("<link\\b[^>]*>", RegexOptions.IgnoreCase)]
    private static partial Regex LinkTag();
}
