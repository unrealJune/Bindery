using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using Bindery.Host.Data;
using Bindery.Host.Downloads;
using Bindery.Host.Push;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>
/// Push (docs/CLIENT-API.md §3.7): a device says where to reach it, and is told when a book
/// on its person's shelf gains content.
/// </summary>
[Collection(BinderyCollection.Name)]
public sealed class PushTests(BinderyFixture fixture)
{
    private static int _work;

    private static string DeviceToken() => Convert.ToHexString(Guid.NewGuid().ToByteArray().Concat(Guid.NewGuid().ToByteArray()).ToArray()).ToLowerInvariant();

    private static async Task RegisterAsync(HttpClient client, string token, string environment = "production")
    {
        using var response = await client.PutAsJsonAsync("/client/v1/device/push", new { provider = "apns", token, environment });
        Assert.Equal(HttpStatusCode.NoContent, response.StatusCode);
    }

    private async Task<(Guid Book, string Url)> MakeBookAsync(HttpClient client)
    {
        var url = $"https://stub.invalid/works/{Interlocked.Increment(ref _work) + 9000}";

        using var enqueued = await client.PostAsJsonAsync("/api/downloads", new { url });
        var accepted = await enqueued.Content.ReadFromJsonAsync<JsonElementJob>();
        var job = await fixture.WaitForJobAsync(accepted!.Id);

        Assert.Equal("succeeded", job.Status);
        return (job.BookId!.Value, url);
    }

    /// <summary>An update nobody asked for, as the scheduler or a plugin's hint would start one.</summary>
    private async Task<JsonElementJob> UpdateAsync(Guid book, string? newChapter)
    {
        fixture.Plugin.NewChapter = newChapter;

        try
        {
            Guid id;

            using (var scope = fixture.CreateScope())
            {
                var result = await scope.ServiceProvider.GetRequiredService<DownloadService>()
                    .EnqueueUpdateAsync(book, null, CancellationToken.None);
                Assert.True(result.Accepted, result.Problem);
                id = result.Job!.Id;
            }

            using var admin = fixture.ClientFor("dev", admin: true);
            var deadline = DateTimeOffset.UtcNow.AddSeconds(30);

            while (true)
            {
                var job = await admin.GetFromJsonAsync<JsonElementJob>($"/api/downloads/{id}");

                if (job!.Status is "succeeded" or "unchanged" or "failed" or "cancelled")
                {
                    return job;
                }

                Assert.True(DateTimeOffset.UtcNow < deadline, "the update never finished");
                await Task.Delay(100);
            }
        }
        finally
        {
            fixture.Plugin.NewChapter = null;
        }
    }

    [Fact]
    public async Task The_session_offers_push_when_the_server_can_send_it()
    {
        var session = await fixture.Client.GetFromJsonAsync<JsonElement>("/client/v1/");

        Assert.Equal("1.3", session.GetProperty("api").GetProperty("version").GetString());
        Assert.Contains("push", session.GetProperty("capabilities").EnumerateArray().Select(item => item.GetString()));
        Assert.Equal(["apns"], session.GetProperty("push").GetProperty("providers").EnumerateArray().Select(item => item.GetString()));
    }

    [Theory]
    [InlineData("fcm", "00112233445566778899aabbccddeeff", "production")]
    [InlineData("apns", "00112233445566778899aabbccddeeff", "staging")]
    [InlineData("apns", "not a token", "production")]
    [InlineData("apns", "0011", "production")]
    [InlineData("apns", "00112233445566778899aabbccddeef/", "production")]
    [InlineData(null, null, null)]
    public async Task A_registration_the_server_cannot_use_is_refused(string? provider, string? token, string? environment)
    {
        using var someone = fixture.ClientFor("push-refused");
        using var response = await someone.PutAsJsonAsync("/client/v1/device/push", new { provider, token, environment });

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal("invalid_push", (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("error").GetString());
    }

    [Fact]
    public async Task A_book_filed_with_new_content_is_pushed_to_whoever_holds_it_and_nobody_else()
    {
        using var alice = fixture.ClientFor("push-alice");
        using var bob = fixture.ClientFor("push-bob");
        var hers = DeviceToken();
        var his = DeviceToken();
        await RegisterAsync(alice, hers);
        await RegisterAsync(bob, his, "development");

        var (book, _) = await MakeBookAsync(alice);

        // Filing a book for the first time is not news to a device: its person asked for it.
        Assert.Empty(fixture.Apple.To(hers));

        var job = await UpdateAsync(book, "A chapter posted today.");
        Assert.Equal("succeeded", job.Status);

        var push = Assert.Single(fixture.Apple.To(hers));
        Assert.Empty(fixture.Apple.To(his));

        Assert.Equal("api.push.apple.com", push.Url.Host);
        Assert.Equal(HttpVersion.Version20, push.Version);
        Assert.Equal(FakeApple.Topic, push.Headers["apns-topic"]);
        Assert.Equal("alert", push.Headers["apns-push-type"]);
        Assert.Equal($"book-{book:N}", push.Headers["apns-collapse-id"]);

        var payload = JsonDocument.Parse(push.Body).RootElement;
        var aps = payload.GetProperty("aps");
        Assert.Equal("New chapters", aps.GetProperty("alert").GetProperty("title").GetString());
        Assert.False(string.IsNullOrWhiteSpace(aps.GetProperty("alert").GetProperty("body").GetString()));
        Assert.Equal(1, aps.GetProperty("content-available").GetInt32());
        Assert.Equal(book, payload.GetProperty("bindery").GetProperty("book").GetGuid());
    }

    [Fact]
    public async Task A_push_is_signed_as_apple_expects()
    {
        using var reader = fixture.ClientFor("push-signed");
        var device = DeviceToken();
        await RegisterAsync(reader, device);

        var (book, _) = await MakeBookAsync(reader);
        await UpdateAsync(book, "Signed.");

        var authorization = Assert.Single(fixture.Apple.To(device)).Headers["authorization"];
        Assert.StartsWith("bearer ", authorization);

        var bearer = authorization["bearer ".Length..];
        var parts = bearer.Split('.');
        var header = JsonDocument.Parse(FakeApple.Decode(parts[0])).RootElement;
        var claims = JsonDocument.Parse(FakeApple.Decode(parts[1])).RootElement;

        Assert.Equal("ES256", header.GetProperty("alg").GetString());
        Assert.Equal(FakeApple.KeyId, header.GetProperty("kid").GetString());
        Assert.Equal(FakeApple.TeamId, claims.GetProperty("iss").GetString());
        Assert.InRange(claims.GetProperty("iat").GetInt64(), DateTimeOffset.UtcNow.AddMinutes(-50).ToUnixTimeSeconds(), DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        Assert.True(fixture.Apple.Verifies(bearer));
    }

    [Fact]
    public async Task An_update_that_changes_nothing_is_not_pushed()
    {
        using var reader = fixture.ClientFor("push-unchanged");
        var device = DeviceToken();
        await RegisterAsync(reader, device);

        var (book, _) = await MakeBookAsync(reader);
        var job = await UpdateAsync(book, newChapter: null);

        Assert.Equal("unchanged", job.Status);
        Assert.Empty(fixture.Apple.To(device));
    }

    [Fact]
    public async Task A_development_build_is_reached_through_apples_sandbox()
    {
        using var reader = fixture.ClientFor("push-sandbox");
        var device = DeviceToken();
        await RegisterAsync(reader, device, "development");

        var (book, _) = await MakeBookAsync(reader);
        await UpdateAsync(book, "From Xcode.");

        Assert.Equal("api.sandbox.push.apple.com", Assert.Single(fixture.Apple.To(device)).Url.Host);
    }

    [Fact]
    public async Task A_device_that_unregisters_is_left_alone()
    {
        using var reader = fixture.ClientFor("push-off");
        var device = DeviceToken();
        await RegisterAsync(reader, device);

        using (var removed = await reader.DeleteAsync("/client/v1/device/push"))
        {
            Assert.Equal(HttpStatusCode.NoContent, removed.StatusCode);
        }

        using (var again = await reader.DeleteAsync("/client/v1/device/push"))
        {
            Assert.Equal(HttpStatusCode.NoContent, again.StatusCode);
        }

        var (book, _) = await MakeBookAsync(reader);
        await UpdateAsync(book, "Unheard.");

        Assert.Empty(fixture.Apple.To(device));
    }

    [Fact]
    public async Task Registering_again_replaces_the_device_token()
    {
        using var reader = fixture.ClientFor("push-replaced");
        var old = DeviceToken();
        var current = DeviceToken();
        await RegisterAsync(reader, old);
        await RegisterAsync(reader, current);

        var (book, _) = await MakeBookAsync(reader);
        await UpdateAsync(book, "To the new token.");

        Assert.Empty(fixture.Apple.To(old));
        Assert.Single(fixture.Apple.To(current));
    }

    [Fact]
    public async Task A_phone_paired_as_someone_else_stops_hearing_about_the_first_shelf()
    {
        using var first = fixture.ClientFor("push-handed-on-from");
        using var second = fixture.ClientFor("push-handed-on-to");
        var device = DeviceToken();
        await RegisterAsync(first, device);
        await RegisterAsync(second, device);

        var (book, _) = await MakeBookAsync(first);
        await UpdateAsync(book, "Not for the new owner of the phone.");

        Assert.Empty(fixture.Apple.To(device));
    }

    [Fact]
    public async Task A_token_apple_no_longer_knows_is_forgotten()
    {
        using var reader = fixture.ClientFor("push-gone");
        var device = DeviceToken();
        await RegisterAsync(reader, device);
        fixture.Apple.Unregistered[device] = true;

        var (book, _) = await MakeBookAsync(reader);
        await UpdateAsync(book, "First.");
        await UpdateAsync(book, "Second.");

        // Asked once, told it was gone, and not asked again.
        Assert.Single(fixture.Apple.To(device));

        using var scope = fixture.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        Assert.False(await db.DevicePushes.AnyAsync(push => push.Token == device));
    }

    [Fact]
    public void A_title_reaches_the_payload_as_data()
    {
        var book = Guid.NewGuid();
        var payload = ApnsClient.Payload(new ApnsAlert("New chapters", "He said \"no\" — {\"aps\":{}}", "c", "t", book));
        var parsed = JsonDocument.Parse(payload).RootElement;

        Assert.Equal("He said \"no\" — {\"aps\":{}}", parsed.GetProperty("aps").GetProperty("alert").GetProperty("body").GetString());
        Assert.True(Encoding.UTF8.GetByteCount(payload) < 4096);
    }
}
