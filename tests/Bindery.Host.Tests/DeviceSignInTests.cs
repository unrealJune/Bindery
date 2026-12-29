using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Web;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

namespace Bindery.Host.Tests;

/// <summary>Signing in from the app and adding a book with what it gets (docs/CLIENT-API.md §2.2, §7).</summary>
[Collection(BinderyCollection.Name)]
public sealed partial class DeviceSignInTests(BinderyFixture fixture)
{
    private const string State = "state-1234";

    private static readonly string Verifier = new('v', 64);

    private static string ChallengeFor(string verifier) =>
        Convert.ToBase64String(SHA256.HashData(Encoding.ASCII.GetBytes(verifier))).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    private static string ConnectUrl(string name = "Pixel") => $"/connect?name={Uri.EscapeDataString(name)}&challenge={ChallengeFor(Verifier)}&state={State}";

    /// <summary>The person's half: open the page, press the button, and be sent back to the app.</summary>
    private async Task<string> ApproveAsync(string name = "Pixel")
    {
        var html = await fixture.Client.GetStringAsync(ConnectUrl(name));

        using var answer = await fixture.Client.PostAsync("/connect", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["Name"] = name,
            ["Challenge"] = ChallengeFor(Verifier),
            ["State"] = State,
            ["__RequestVerificationToken"] = AntiforgeryField().Match(html).Groups[1].Value
        }));

        Assert.Equal(HttpStatusCode.Redirect, answer.StatusCode);
        var back = answer.Headers.Location!;
        Assert.Equal("bindery://signin", back.GetLeftPart(UriPartial.Path).TrimEnd('/'));

        var query = HttpUtility.ParseQueryString(back.Query);
        Assert.Equal(State, query["state"]);
        return query["code"]!;
    }

    private Task<HttpResponseMessage> RedeemAsync(string code, string verifier) =>
        fixture.Client.PostAsJsonAsync("/connect/token", new { code, verifier });

    [Fact]
    public async Task Signing_in_gives_the_device_a_token_that_may_add_books()
    {
        using var answer = await RedeemAsync(await ApproveAsync("My Pixel"), Verifier);
        Assert.Equal(HttpStatusCode.OK, answer.StatusCode);
        Assert.True(answer.Headers.CacheControl!.NoStore);
        var secret = (await answer.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;

        using var scope = fixture.CreateScope();
        var token = await scope.ServiceProvider.GetRequiredService<FeedTokenService>().ValidateAsync(secret, CancellationToken.None);
        Assert.Equal(("My Pixel", "dev", true), (token!.Name, token.Subject, token.CanAddBooks));
    }

    [Fact]
    public async Task A_code_works_once()
    {
        var code = await ApproveAsync();
        using var first = await RedeemAsync(code, Verifier);
        using var second = await RedeemAsync(code, Verifier);
        Assert.Equal((HttpStatusCode.OK, HttpStatusCode.BadRequest), (first.StatusCode, second.StatusCode));
    }

    [Fact]
    public async Task A_wrong_verifier_spends_the_code()
    {
        var code = await ApproveAsync();
        using var thief = await RedeemAsync(code, new string('x', 64));
        using var owner = await RedeemAsync(code, Verifier);
        Assert.Equal((HttpStatusCode.BadRequest, HttpStatusCode.BadRequest), (thief.StatusCode, owner.StatusCode));
    }

    [Fact]
    public void A_code_expires()
    {
        var clock = new Clock();
        var signIn = new DeviceSignIn(clock);
        var code = signIn.Grant("sam", "Pixel", ChallengeFor(Verifier));
        clock.Now += DeviceSignIn.Lifetime;
        Assert.Null(signIn.Redeem(code, Verifier));
    }

    [Fact]
    public async Task Only_the_connect_page_may_send_a_form_to_the_app()
    {
        using var connect = await fixture.Client.GetAsync(ConnectUrl());
        using var elsewhere = await fixture.Client.GetAsync("/feedtokens");
        Assert.Contains("form-action bindery: 'self'", connect.Headers.GetValues("Content-Security-Policy").Single());
        Assert.DoesNotContain("bindery:", elsewhere.Headers.GetValues("Content-Security-Policy").Single());
    }

    [Theory]
    [InlineData("/connect")]
    [InlineData("/connect?challenge=short&state=state-1234")]
    public async Task An_incomplete_link_offers_no_button(string url)
    {
        using var answer = await fixture.Client.GetAsync(url);
        Assert.Equal(HttpStatusCode.BadRequest, answer.StatusCode);
        Assert.DoesNotContain("name=\"Challenge\"", await answer.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task Approving_needs_the_antiforgery_token()
    {
        using var answer = await fixture.Client.PostAsync("/connect", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["Challenge"] = ChallengeFor(Verifier),
            ["State"] = State
        }));
        Assert.Equal(HttpStatusCode.BadRequest, answer.StatusCode);
    }

    [Fact]
    public async Task An_ingested_address_becomes_a_book_on_the_callers_shelf()
    {
        using var answer = await fixture.Client.PostAsJsonAsync("/client/v1/ingest", new { url = "https://stub.invalid/works/8801" });
        Assert.Equal(HttpStatusCode.Accepted, answer.StatusCode);

        var job = await fixture.WaitForJobAsync((await answer.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("id").GetGuid());
        Assert.Equal("succeeded", job.Status);

        using var book = await fixture.Client.GetAsync($"/client/v1/books/{job.BookId}");
        Assert.Equal(HttpStatusCode.OK, book.StatusCode);
    }

    [Theory]
    [InlineData("not a url")]
    [InlineData("file:///etc/passwd")]
    [InlineData(null)]
    public async Task An_address_nothing_can_fetch_is_refused_with_a_reason(string? url)
    {
        using var answer = await fixture.Client.PostAsJsonAsync("/client/v1/ingest", new { url });
        Assert.Equal(HttpStatusCode.BadRequest, answer.StatusCode);
        var body = await answer.Content.ReadFromJsonAsync<JsonElement>();
        Assert.Equal("not_accepted", body.GetProperty("error").GetString());
        Assert.False(string.IsNullOrEmpty(body.GetProperty("message").GetString()));
    }

    [GeneratedRegex("name=\"__RequestVerificationToken\"[^>]*value=\"([^\"]+)\"")]
    private static partial Regex AntiforgeryField();

    private sealed class Clock : TimeProvider
    {
        public DateTimeOffset Now { get; set; } = DateTimeOffset.UnixEpoch;

        public override DateTimeOffset GetUtcNow() => Now;
    }
}

/// <summary>
/// The same under <c>Auth:Mode=Oidc</c>, where tokens are really checked: what separates a
/// device that signed in from one that was handed a token.
/// </summary>
public sealed class DeviceScopeTests : IAsyncLifetime
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "bindery-tests", Guid.NewGuid().ToString("N"));
    private WebApplicationFactory<Program> _factory = default!;
    private HttpClient _client = default!;

    public Task InitializeAsync()
    {
        Directory.CreateDirectory(Path.Combine(_root, "library"));
        Directory.CreateDirectory(Path.Combine(_root, "data"));

        _factory = new WebApplicationFactory<Program>().WithWebHostBuilder(host =>
        {
            host.UseSetting("ENVIRONMENT", Environments.Development);
            host.UseSetting("Bindery:Auth:Mode", "Oidc");
            host.UseSetting("Bindery:Auth:Authority", "https://auth.invalid/");
            host.UseSetting("Bindery:Auth:ClientId", "test-client");
            host.UseSetting("Bindery:Auth:ClientSecret", "test-secret");
            host.UseSetting("Bindery:DataPath", Path.Combine(_root, "data"));
            host.UseSetting("Bindery:LibraryPath", Path.Combine(_root, "library"));
            host.UseSetting("Bindery:Plugins:Token", "test-token");
        });

        _client = _factory.CreateClient(new WebApplicationFactoryClientOptions { AllowAutoRedirect = false });
        return Task.CompletedTask;
    }

    public async Task DisposeAsync()
    {
        _client.Dispose();
        await _factory.DisposeAsync();

        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch (IOException)
        {
            // A temp directory that outlives the test run is not worth failing it over.
        }
    }

    private async Task<string> TokenAsync(bool canAddBooks)
    {
        using var scope = _factory.Services.CreateScope();
        var tokens = scope.ServiceProvider.GetRequiredService<FeedTokenService>();
        return (await tokens.IssueAsync("phone", "sam", CancellationToken.None, canAddBooks)).Secret;
    }

    private async Task<(HttpStatusCode Status, JsonElement Body)> SendAsync(HttpMethod method, string path, string token, object? body = null)
    {
        using var request = new HttpRequestMessage(method, path) { Content = body is null ? null : JsonContent.Create(body) };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var answer = await _client.SendAsync(request);
        return (answer.StatusCode, await answer.Content.ReadFromJsonAsync<JsonElement>());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Only_a_device_that_signed_in_may_add_books(bool signedIn)
    {
        var token = await TokenAsync(signedIn);

        var session = await SendAsync(HttpMethod.Get, "/client/v1/", token);
        Assert.Equal(signedIn, session.Body.GetProperty("device").GetProperty("canAddBooks").GetBoolean());

        // No plugin is installed here, so being let in looks like being told nothing can fetch it.
        var ingest = await SendAsync(HttpMethod.Post, "/client/v1/ingest", token, new { url = "https://stub.invalid/works/1" });
        Assert.Equal(signedIn ? HttpStatusCode.BadRequest : HttpStatusCode.Forbidden, ingest.Status);
        Assert.Equal(signedIn ? "not_accepted" : "not_allowed", ingest.Body.GetProperty("error").GetString());
    }

    [Theory]
    [InlineData("/api/downloads")]
    [InlineData("/connect")]
    [InlineData("/feedtokens")]
    public async Task Signing_in_opens_nothing_else(string path)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, path);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", await TokenAsync(canAddBooks: true));
        using var answer = await _client.SendAsync(request);
        Assert.Equal(HttpStatusCode.Redirect, answer.StatusCode);
        Assert.Contains("/signin", answer.Headers.Location!.ToString());
    }

    [Fact]
    public async Task The_connect_page_comes_back_after_signing_in()
    {
        using var answer = await _client.GetAsync("/connect?name=Pixel&challenge=abc&state=12345678");
        Assert.Equal(HttpStatusCode.Redirect, answer.StatusCode);
        Assert.Contains(Uri.EscapeDataString("/connect?name=Pixel&challenge=abc&state=12345678"), answer.Headers.Location!.ToString());
    }
}
