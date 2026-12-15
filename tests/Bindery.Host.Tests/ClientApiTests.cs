using System.Net;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text.Json;
using Bindery.Host.Data;
using Bindery.Host.Opds;
using Bindery.Host.Security;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>
/// The client API (docs/CLIENT-API.md): what a native reading app syncs against.
/// </summary>
[Collection(BinderyCollection.Name)]
public sealed class ClientApiTests(BinderyFixture fixture)
{
    private static int _work;

    private async Task<Guid> MakeBookAsync(HttpClient? client = null)
    {
        client ??= fixture.Client;
        var url = $"https://stub.invalid/works/{Interlocked.Increment(ref _work) + 7000}";

        using var enqueued = await client.PostAsJsonAsync("/api/downloads", new { url });
        var accepted = await enqueued.Content.ReadFromJsonAsync<JsonElementJob>();
        var job = await fixture.WaitForJobAsync(accepted!.Id);

        Assert.Equal("succeeded", job.Status);
        return job.BookId!.Value;
    }

    private static object Locator(double total, int spine = 3, double progression = 0.5) => new
    {
        href = "OEBPS/chapter-3.xhtml",
        spineIndex = spine,
        progression,
        totalProgression = total
    };

    [Fact]
    public async Task The_session_names_the_api_version_and_its_capabilities()
    {
        var session = await fixture.Client.GetFromJsonAsync<JsonElement>("/client/v1/");

        Assert.Equal("1.2", session.GetProperty("api").GetProperty("version").GetString());
        Assert.Contains("progress", session.GetProperty("capabilities").EnumerateArray().Select(item => item.GetString()));
        Assert.Contains("highlights", session.GetProperty("capabilities").EnumerateArray().Select(item => item.GetString()));
        Assert.NotEqual(Guid.Empty, session.GetProperty("device").GetProperty("id").GetGuid());
        // No collector is configured here, so clients are told nothing about one.
        Assert.False(session.TryGetProperty("telemetry", out _));
    }

    [Theory]
    [InlineData("https://otlp.example.com/", "https://otlp.example.com")]
    [InlineData(" https://otlp.example.com/base ", "https://otlp.example.com/base")]
    [InlineData("", null)]
    [InlineData(null, null)]
    [InlineData("otlp.example.com", null)]
    [InlineData("javascript:alert(1)", null)]
    public void Only_a_whole_web_address_is_offered_to_clients_for_telemetry(string? configured, string? offered)
    {
        Assert.Equal(offered, Bindery.Host.Endpoints.TelemetryInfo.From(configured)?.Otlp);
    }

    [Fact]
    public async Task The_library_revision_changes_when_a_book_arrives_and_answers_304_until_then()
    {
        await MakeBookAsync();

        using var first = await fixture.Client.GetAsync("/client/v1/library");
        var etag = first.Headers.ETag;
        Assert.NotNull(etag);

        using var conditional = new HttpRequestMessage(HttpMethod.Get, "/client/v1/library");
        conditional.Headers.IfNoneMatch.Add(etag);
        using var unchanged = await fixture.Client.SendAsync(conditional);
        Assert.Equal(HttpStatusCode.NotModified, unchanged.StatusCode);

        await MakeBookAsync();

        using var again = new HttpRequestMessage(HttpMethod.Get, "/client/v1/library");
        again.Headers.IfNoneMatch.Add(etag);
        using var changed = await fixture.Client.SendAsync(again);
        Assert.Equal(HttpStatusCode.OK, changed.StatusCode);
        Assert.NotEqual(etag, changed.Headers.ETag);
    }

    [Fact]
    public async Task A_listed_file_hash_is_the_hash_of_the_bytes_its_link_serves()
    {
        var bookId = await MakeBookAsync();

        var book = await fixture.Client.GetFromJsonAsync<JsonElement>($"/client/v1/books/{bookId}");
        var file = book.GetProperty("files").EnumerateArray().First();

        var bytes = await fixture.Client.GetByteArrayAsync(file.GetProperty("href").GetString());

        Assert.Equal(file.GetProperty("sizeBytes").GetInt64(), bytes.LongLength);
        Assert.Equal(file.GetProperty("sha256").GetString(), Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant());
        Assert.False(string.IsNullOrEmpty(book.GetProperty("revision").GetString()));
    }

    [Fact]
    public async Task Walking_every_page_sees_every_book_once_under_one_revision()
    {
        await MakeBookAsync();
        await MakeBookAsync();
        await MakeBookAsync();

        var library = await fixture.Client.GetFromJsonAsync<JsonElement>("/client/v1/library");
        var seen = new List<Guid>();
        var page = 0;
        int pageCount;

        do
        {
            var result = await fixture.Client.GetFromJsonAsync<JsonElement>($"/client/v1/books?page={page}&size=2");
            Assert.Equal(library.GetProperty("revision").GetString(), result.GetProperty("revision").GetString());
            seen.AddRange(result.GetProperty("items").EnumerateArray().Select(item => item.GetProperty("id").GetGuid()));
            pageCount = result.GetProperty("pageCount").GetInt32();
            page++;
        }
        while (page < pageCount);

        Assert.Equal(library.GetProperty("bookCount").GetInt32(), seen.Count);
        Assert.Equal(seen.Count, seen.Distinct().Count());
    }

    [Fact]
    public async Task Someone_elses_book_is_not_found_everywhere()
    {
        var bookId = await MakeBookAsync();
        using var stranger = fixture.ClientFor("client-api-stranger");

        foreach (var path in new[] { "", "/files/epub", "/cover", "/progress" })
        {
            using var response = await stranger.GetAsync($"/client/v1/books/{bookId}{path}");
            Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
        }

        using var put = await stranger.PutAsJsonAsync($"/client/v1/books/{bookId}/progress", new { locator = Locator(0.2) });
        Assert.Equal(HttpStatusCode.NotFound, put.StatusCode);
    }

    [Fact]
    public async Task A_position_round_trips_as_a_locator()
    {
        var bookId = await MakeBookAsync();
        var readAt = DateTimeOffset.UtcNow.AddHours(-2);

        using var put = await fixture.Client.PutAsJsonAsync(
            $"/client/v1/books/{bookId}/progress", new { locator = Locator(0.25), readAt });
        Assert.Equal(HttpStatusCode.OK, put.StatusCode);

        var position = await fixture.Client.GetFromJsonAsync<JsonElement>($"/client/v1/books/{bookId}/progress");

        Assert.True(position.GetProperty("mine").GetBoolean());
        Assert.Equal(0.25, position.GetProperty("percentage").GetDouble());
        Assert.Equal(3, position.GetProperty("locator").GetProperty("spineIndex").GetInt32());
        Assert.Equal("OEBPS/chapter-3.xhtml", position.GetProperty("locator").GetProperty("href").GetString());
        Assert.Equal(readAt.ToUnixTimeSeconds(), position.GetProperty("readAt").GetDateTimeOffset().ToUnixTimeSeconds());

        var all = await fixture.Client.GetFromJsonAsync<JsonElement>("/client/v1/progress");
        Assert.Contains(all.GetProperty("items").EnumerateArray(), item => item.GetProperty("bookId").GetGuid() == bookId);
    }

    [Fact]
    public async Task An_older_reading_does_not_overrule_a_newer_one_from_the_same_device()
    {
        var bookId = await MakeBookAsync();
        var now = DateTimeOffset.UtcNow;

        using var newer = await fixture.Client.PutAsJsonAsync(
            $"/client/v1/books/{bookId}/progress", new { locator = Locator(0.6), readAt = now.AddMinutes(-5) });
        using var older = await fixture.Client.PutAsJsonAsync(
            $"/client/v1/books/{bookId}/progress", new { locator = Locator(0.1), readAt = now.AddHours(-3) });

        Assert.Equal(HttpStatusCode.OK, older.StatusCode);
        var answered = await older.Content.ReadFromJsonAsync<JsonElement>();
        Assert.Equal(0.6, answered.GetProperty("percentage").GetDouble());
    }

    [Fact]
    public async Task A_read_answers_with_the_newest_position_among_the_persons_devices()
    {
        var bookId = await MakeBookAsync();
        var now = DateTimeOffset.UtcNow;

        using var mine = await fixture.Client.PutAsJsonAsync(
            $"/client/v1/books/{bookId}/progress", new { locator = Locator(0.3), readAt = now.AddHours(-1) });

        // Another device of the same person, and a device of someone else's, both later.
        using (var scope = fixture.CreateScope())
        {
            var tokens = scope.ServiceProvider.GetRequiredService<FeedTokenService>();
            var progress = scope.ServiceProvider.GetRequiredService<ReadProgressService>();
            var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();

            var tablet = await tokens.IssueAsync("Tablet", "dev", CancellationToken.None);
            Assert.True(await progress.RecordAsync(
                "dev", bookId, tablet.Entity.Id, """{"spineIndex":9,"progression":0.1,"totalProgression":0.8}""",
                0.8, "Tablet", now.AddMinutes(-10), CancellationToken.None));

            var theirs = await tokens.IssueAsync("Not mine", "client-api-other", CancellationToken.None);
            db.ReadProgress.Add(new ReadProgressEntity
            {
                BookId = bookId, TokenId = theirs.Entity.Id, Progress = "x", Percentage = 0.99, UpdatedAt = now
            });
            await db.SaveChangesAsync();
        }

        var position = await fixture.Client.GetFromJsonAsync<JsonElement>($"/client/v1/books/{bookId}/progress");

        Assert.Equal(0.8, position.GetProperty("percentage").GetDouble());
        Assert.False(position.GetProperty("mine").GetBoolean());
        Assert.Equal("Tablet", position.GetProperty("device").GetProperty("name").GetString());
        Assert.Equal(9, position.GetProperty("locator").GetProperty("spineIndex").GetInt32());
    }

    [Fact]
    public async Task A_kosync_position_is_offered_as_a_percentage_without_a_locator()
    {
        var bookId = await MakeBookAsync();

        using var put = await fixture.Client.PutAsJsonAsync("/opds/syncs/progress", new
        {
            document = $"urn:bindery:book:{bookId:N}",
            progress = "/body/DocFragment[3]/body/p[12]",
            percentage = 0.42
        });
        Assert.Equal(HttpStatusCode.OK, put.StatusCode);

        var position = await fixture.Client.GetFromJsonAsync<JsonElement>($"/client/v1/books/{bookId}/progress");

        Assert.Equal(JsonValueKind.Null, position.GetProperty("locator").ValueKind);
        Assert.Equal(0.42, position.GetProperty("percentage").GetDouble());
    }

    [Theory]
    [InlineData("""{}""")]
    [InlineData("""{"locator":{"spineIndex":-1,"progression":0.5,"totalProgression":0.5}}""")]
    [InlineData("""{"locator":{"spineIndex":1,"progression":1.5,"totalProgression":0.5}}""")]
    [InlineData("""{"locator":{"spineIndex":1,"progression":0.5,"totalProgression":-0.1}}""")]
    public async Task A_locator_that_makes_no_sense_is_refused(string body)
    {
        var bookId = await MakeBookAsync();

        using var content = new StringContent(body, System.Text.Encoding.UTF8, "application/json");
        using var put = await fixture.Client.PutAsync($"/client/v1/books/{bookId}/progress", content);

        Assert.Equal(HttpStatusCode.BadRequest, put.StatusCode);
    }
}
