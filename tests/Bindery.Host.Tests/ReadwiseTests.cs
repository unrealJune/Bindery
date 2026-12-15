using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Nodes;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Bindery.Host.Readwise;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Tests;

/// <summary>
/// Copying highlights to Readwise, against a stand-in that behaves as its API documents:
/// same title, author and text is the same highlight, and a change names what it touched.
/// </summary>
[Collection(BinderyCollection.Name)]
public sealed class ReadwiseTests(BinderyFixture fixture)
{
    private const string Good = "good-token-1234";
    private static int _work;

    private sealed class StubReadwise : HttpMessageHandler, IHttpClientFactory
    {
        public Dictionary<long, JsonObject> Highlights { get; } = [];
        public List<string> Requests { get; } = [];
        public string Token { get; set; } = Good;
        public Func<HttpRequestMessage, HttpResponseMessage?> Before { get; set; } = _ => null;
        private long _next = 100;

        public HttpClient CreateClient(string name) =>
            new(this, disposeHandler: false) { BaseAddress = new Uri("http://readwise.invalid/") };

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests.Add($"{request.Method} {request.RequestUri!.PathAndQuery}");

            if (request.Headers.Authorization is not { Scheme: "Token" } auth || auth.Parameter != Token)
            {
                return new(HttpStatusCode.Unauthorized);
            }

            // Not every server reads a body sent without a length.
            Assert.True(request.Content is null || request.Content.Headers.ContentLength > 0);

            if (Before(request) is { } instead)
            {
                return instead;
            }

            var path = request.RequestUri.AbsolutePath;

            if (path == "/api/v2/auth/")
            {
                return new(HttpStatusCode.NoContent);
            }

            if (path == "/api/v2/highlights/" && request.Method == HttpMethod.Post)
            {
                var sent = (await request.Content!.ReadFromJsonAsync<JsonObject>(cancellationToken))!["highlights"]![0]!.AsObject();
                var same = Highlights.Where(held => (string)held.Value["text"]! == (string)sent["text"]!
                    && (string)held.Value["title"]! == (string)sent["title"]!).Select(held => held.Key).ToList();
                var modified = new JsonArray();

                if (same.Count == 0)
                {
                    sent["color"] = "yellow";
                    Highlights[++_next] = sent.DeepClone().AsObject();
                    modified.Add(_next);
                }

                return Json(new JsonArray(new JsonObject { ["id"] = 7, ["title"] = (string)sent["title"]!, ["modified_highlights"] = modified }));
            }

            if (path == "/api/v2/highlights/")
            {
                return Json(new JsonObject
                {
                    ["next"] = null,
                    ["results"] = new JsonArray([.. Highlights.Select(held => new JsonObject { ["id"] = held.Key, ["text"] = (string)held.Value["text"]! })])
                });
            }

            var id = long.Parse(path.Split('/')[4]);

            if (!Highlights.TryGetValue(id, out var existing))
            {
                return new(HttpStatusCode.NotFound);
            }

            if (request.Method == HttpMethod.Delete)
            {
                Highlights.Remove(id);
                return new(HttpStatusCode.NoContent);
            }

            foreach (var (key, value) in (await request.Content!.ReadFromJsonAsync<JsonObject>(cancellationToken))!)
            {
                existing[key] = value?.DeepClone();
            }

            return Json(existing.DeepClone());
        }

        private static HttpResponseMessage Json(JsonNode body) =>
            new(HttpStatusCode.OK) { Content = new StringContent(body.ToJsonString(), null, "application/json") };
    }

    private sealed class Person(IServiceScope scope, StubReadwise readwise, string owner) : IDisposable
    {
        public StubReadwise Readwise => readwise;
        public string Owner => owner;
        public BinderyDbContext Db { get; } = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        public HighlightService Highlights { get; } = scope.ServiceProvider.GetRequiredService<HighlightService>();

        public ReadwiseService Service { get; } = new(
            scope.ServiceProvider.GetRequiredService<BinderyDbContext>(),
            new ReadwiseClient(readwise),
            scope.ServiceProvider.GetRequiredService<IDataProtectionProvider>(),
            Options.Create(new BinderyOptions { Readwise = { RequestSpacing = TimeSpan.Zero } }),
            NullLogger<ReadwiseService>.Instance);

        public async Task<Guid> MarkAsync(Guid book, string text, string? note = null, string color = "yellow", Guid? id = null)
        {
            var change = new HighlightChange(id ?? Guid.NewGuid(), book, text, note, color, null, null, "Chapter 1", null, 1, 0.5, 0.1, null, null, false);
            var outcome = (await Highlights.ApplyAsync(owner, [change], default))[0];
            Assert.Equal(HighlightStatus.Stored, outcome.Status);
            return change.Id;
        }

        public Task<ReadwiseAccountEntity> AccountAsync() => Db.ReadwiseAccounts.AsNoTracking().SingleAsync(row => row.Owner == owner);

        public void Dispose() => scope.Dispose();
    }

    /// <summary>A person of their own, so that nothing other tests marked is theirs.</summary>
    private async Task<(Person Person, Guid Book)> StartAsync(bool connect = true)
    {
        var url = $"https://stub.invalid/works/{Interlocked.Increment(ref _work) + 95000}";
        using var enqueued = await fixture.Client.PostAsJsonAsync("/api/downloads", new { url });
        var accepted = await enqueued.Content.ReadFromJsonAsync<JsonElementJob>();
        var job = await fixture.WaitForJobAsync(accepted!.Id);
        var book = job.BookId!.Value;

        var person = new Person(fixture.Services.CreateScope(), new StubReadwise(), $"readwise-{Guid.NewGuid():N}");
        person.Db.Shelves.Add(new ShelfEntryEntity { Owner = person.Owner, BookId = book, AddedAt = DateTimeOffset.UtcNow });
        await person.Db.SaveChangesAsync();

        if (connect)
        {
            Assert.Null(await person.Service.ConnectAsync(person.Owner, $" {Good}\n", default));
        }

        return (person, book);
    }

    [Fact]
    public async Task A_highlight_is_sent_once_with_its_book_and_then_kept_up_to_date()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        var id = await person.MarkAsync(book, "Marked", "Why", "green");

        Assert.Equal(1, await person.Service.SyncAsync(person.Owner, default));
        var sent = Assert.Single(person.Readwise.Highlights).Value;
        Assert.Equal("Marked", (string)sent["text"]!);
        Assert.Equal("Why", (string)sent["note"]!);
        Assert.Equal("green", (string)sent["color"]!);
        Assert.Equal("books", (string)sent["category"]!);
        Assert.NotEmpty((string)sent["title"]!);

        Assert.Equal(0, await person.Service.SyncAsync(person.Owner, default));

        Assert.Null(await person.Highlights.EditAsync(person.Owner, id, null, "pink", default));
        await person.Service.SyncAsync(person.Owner, default);
        sent = Assert.Single(person.Readwise.Highlights).Value;
        Assert.Equal("", (string)sent["note"]!);
        Assert.Equal("pink", (string)sent["color"]!);

        Assert.True(await person.Highlights.DeleteAsync(person.Owner, id, default));
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Empty(person.Readwise.Highlights);
        Assert.Equal(0, (await person.Service.StatusAsync(person.Owner, default))!.Waiting);
    }

    [Fact]
    public async Task Nothing_is_sent_for_someone_who_has_not_connected()
    {
        var (person, book) = await StartAsync(connect: false);
        using var _ = person;
        await person.MarkAsync(book, "Private");

        Assert.DoesNotContain(person.Owner, await person.Service.DueAsync(DateTimeOffset.UtcNow, default));
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Empty(person.Readwise.Requests);
    }

    [Fact]
    public async Task Only_the_owners_highlights_are_sent()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.Highlights.ApplyAsync("dev",
            [new HighlightChange(Guid.NewGuid(), book, "Someone else's", null, null, null, null, null, null, 1, 0, 0, null, null, false)], default);
        await person.MarkAsync(book, "Mine");

        await person.Service.SyncAsync(person.Owner, default);
        Assert.Equal("Mine", (string)Assert.Single(person.Readwise.Highlights).Value["text"]!);
    }

    [Fact]
    public async Task Connecting_again_finds_what_is_there_rather_than_doubling_it()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        var id = await person.MarkAsync(book, "Once");
        await person.Service.SyncAsync(person.Owner, default);

        await person.Service.DisconnectAsync(person.Owner, default);
        Assert.Single(person.Readwise.Highlights);
        Assert.Null(await person.Service.StatusAsync(person.Owner, default));

        await person.Highlights.EditAsync(person.Owner, id, "Added while away", "blue", default);
        Assert.Null(await person.Service.ConnectAsync(person.Owner, Good, default));
        await person.Service.SyncAsync(person.Owner, default);

        var sent = Assert.Single(person.Readwise.Highlights).Value;
        Assert.Equal("Added while away", (string)sent["note"]!);
        Assert.Equal("blue", (string)sent["color"]!);
    }

    [Fact]
    public async Task One_deleted_at_Readwise_stays_deleted_there_and_stays_here()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        var id = await person.MarkAsync(book, "Unwanted there");
        await person.Service.SyncAsync(person.Owner, default);
        person.Readwise.Highlights.Clear();

        await person.Highlights.EditAsync(person.Owner, id, "edited", null, default);
        await person.Service.SyncAsync(person.Owner, default);
        await person.Highlights.EditAsync(person.Owner, id, "again", null, default);
        await person.Service.SyncAsync(person.Owner, default);

        Assert.Empty(person.Readwise.Highlights);
        Assert.Single(await person.Highlights.ForBookAsync(person.Owner, book, default));
    }

    [Fact]
    public async Task The_same_words_marked_twice_go_when_the_last_of_them_does()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        var first = await person.MarkAsync(book, "Said twice");
        var second = await person.MarkAsync(book, "Said twice");
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Single(person.Readwise.Highlights);

        await person.Highlights.DeleteAsync(person.Owner, first, default);
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Single(person.Readwise.Highlights);

        await person.Highlights.DeleteAsync(person.Owner, second, default);
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Empty(person.Readwise.Highlights);
    }

    [Fact]
    public async Task A_renamed_book_keeps_the_name_it_was_first_sent_under()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "One");
        await person.Service.SyncAsync(person.Owner, default);
        await person.Db.Books.Where(row => row.Id == book).ExecuteUpdateAsync(set => set.SetProperty(row => row.Title, "Renamed"));
        await person.MarkAsync(book, "Two");
        await person.Service.SyncAsync(person.Owner, default);

        Assert.Single(person.Readwise.Highlights.Values.Select(sent => (string)sent["title"]!).Distinct());
    }

    [Fact]
    public async Task A_refused_token_stops_everything_until_it_is_replaced()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "Waiting");
        person.Readwise.Token = "another-token-5678";

        await person.Service.SyncAsync(person.Owner, default);
        Assert.True((await person.AccountAsync()).NeedsAttention);
        Assert.DoesNotContain(person.Owner, await person.Service.DueAsync(DateTimeOffset.UtcNow.AddYears(1), default));

        var before = person.Readwise.Requests.Count;
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Equal(before, person.Readwise.Requests.Count);

        Assert.NotNull(await person.Service.ConnectAsync(person.Owner, "wrong-token-0000", default));
        Assert.True((await person.AccountAsync()).NeedsAttention);

        Assert.Null(await person.Service.ConnectAsync(person.Owner, "another-token-5678", default));
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Single(person.Readwise.Highlights);
    }

    [Fact]
    public async Task Being_told_to_slow_down_waits_as_long_as_asked_and_loses_nothing()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "Patient");
        person.Readwise.Before = _ => new(HttpStatusCode.TooManyRequests) { Headers = { RetryAfter = new(TimeSpan.FromSeconds(90)) } };

        await person.Service.SyncAsync(person.Owner, default);
        var account = await person.AccountAsync();
        Assert.False(account.NeedsAttention);
        Assert.InRange(account.NextAttemptAt!.Value, DateTimeOffset.UtcNow.AddSeconds(60), DateTimeOffset.UtcNow.AddSeconds(95));
        Assert.DoesNotContain(person.Owner, await person.Service.DueAsync(DateTimeOffset.UtcNow, default));

        person.Readwise.Before = _ => null;
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Single(person.Readwise.Highlights);
        Assert.Equal(0, (await person.AccountAsync()).Failures);
    }

    [Fact]
    public async Task A_failure_after_creating_does_not_make_a_second()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "Half done", color: "purple");
        person.Readwise.Before = request => request.Method == HttpMethod.Patch ? new(HttpStatusCode.BadGateway) : null;
        await person.Service.SyncAsync(person.Owner, default);

        person.Readwise.Before = _ => null;
        await person.Service.SyncAsync(person.Owner, default);
        Assert.Equal("purple", (string)Assert.Single(person.Readwise.Highlights).Value["color"]!);
    }

    [Fact]
    public async Task One_highlight_Readwise_will_not_take_does_not_hold_up_the_rest()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "Refused");
        await person.MarkAsync(book, "Fine");
        var first = true;
        person.Readwise.Before = request =>
        {
            var refuse = first && request.Method == HttpMethod.Post;
            first = first && !refuse;
            return refuse ? new(HttpStatusCode.BadRequest) : null;
        };

        await person.Service.SyncAsync(person.Owner, default);
        Assert.Equal("Fine", (string)Assert.Single(person.Readwise.Highlights).Value["text"]!);
        Assert.Equal(0, await person.Service.SyncAsync(person.Owner, default));
    }

    [Fact]
    public async Task The_token_is_sealed_to_its_owner_and_never_rendered()
    {
        var (person, book) = await StartAsync();
        using var _ = person;
        await person.MarkAsync(book, "Sealed");
        var stored = (await person.AccountAsync()).ProtectedToken;
        Assert.DoesNotContain(Good, stored);

        // The same ciphertext on someone else's row opens nothing.
        var thief = $"thief-{Guid.NewGuid():N}";
        person.Db.ReadwiseAccounts.Add(new ReadwiseAccountEntity { Owner = thief, ProtectedToken = stored, ConnectedAt = DateTimeOffset.UtcNow });
        person.Db.Shelves.Add(new ShelfEntryEntity { Owner = thief, BookId = book, AddedAt = DateTimeOffset.UtcNow });
        await person.Db.SaveChangesAsync();
        await person.Highlights.ApplyAsync(thief,
            [new HighlightChange(Guid.NewGuid(), book, "Stolen", null, null, null, null, null, null, 1, 0, 0, null, null, false)], default);
        await person.Service.SyncAsync(thief, default);
        Assert.Empty(person.Readwise.Highlights);

        person.Db.ReadwiseAccounts.Add(new ReadwiseAccountEntity { Owner = "dev", ProtectedToken = stored, ConnectedAt = DateTimeOffset.UtcNow });
        await person.Db.SaveChangesAsync();
        var page = await fixture.Client.GetStringAsync("/readwise");
        Assert.Contains("Connected", page);
        Assert.DoesNotContain(stored, page);
        await person.Service.DisconnectAsync("dev", default);
    }
}
