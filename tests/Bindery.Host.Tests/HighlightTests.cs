using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Bindery.Host.Library;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>
/// Highlights and notes (docs/CLIENT-API.md §5), and the promise that they outlive the
/// database and a merge.
/// </summary>
[Collection(BinderyCollection.Name)]
public sealed class HighlightTests(BinderyFixture fixture)
{
    private static int _work;

    private async Task<Guid> MakeBookAsync()
    {
        var url = $"https://stub.invalid/works/{Interlocked.Increment(ref _work) + 91000}";
        using var enqueued = await fixture.Client.PostAsJsonAsync("/api/downloads", new { url });
        var accepted = await enqueued.Content.ReadFromJsonAsync<JsonElementJob>();
        var job = await fixture.WaitForJobAsync(accepted!.Id);

        Assert.Equal("succeeded", job.Status);
        return job.BookId!.Value;
    }

    private static Dictionary<string, object?> Item(Guid id, Guid book, string text = "A marked passage", DateTimeOffset? at = null) => new()
    {
        ["id"] = id,
        ["bookId"] = book,
        ["text"] = text,
        ["color"] = "blue",
        ["before"] = "just before ",
        ["after"] = " just after",
        ["chapter"] = "Chapter 3",
        ["locator"] = new { href = "OEBPS/c3.xhtml", spineIndex = 3, progression = 0.5, totalProgression = 0.2 },
        ["modifiedAt"] = at ?? DateTimeOffset.UtcNow.AddMinutes(-5)
    };

    private async Task<JsonElement[]> SendAsync(HttpClient client, params object[] items)
    {
        using var response = await client.PostAsJsonAsync("/client/v1/highlights", new { items });
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        return [.. body.GetProperty("results").EnumerateArray()];
    }

    private static string Status(JsonElement result) => result.GetProperty("status").GetString()!;

    private async Task<(List<JsonElement> Items, string Cursor)> ReadAsync(HttpClient client, string? since = null, int size = 500)
    {
        var items = new List<JsonElement>();

        while (true)
        {
            var page = await client.GetFromJsonAsync<JsonElement>(
                $"/client/v1/highlights?size={size}" + (since is null ? "" : $"&since={since}"));
            items.AddRange(page.GetProperty("items").EnumerateArray());
            since = page.GetProperty("cursor").GetString()!;

            if (!page.GetProperty("more").GetBoolean())
            {
                return (items, since);
            }
        }
    }

    private static Guid IdOf(JsonElement item) => item.GetProperty("id").GetGuid();

    [Fact]
    public async Task A_highlight_round_trips_with_its_note_and_place()
    {
        var book = await MakeBookAsync();
        var id = Guid.NewGuid();
        var item = Item(id, book);
        item["note"] = "Remember this";

        Assert.Equal("stored", Status(Assert.Single(await SendAsync(fixture.Client, item))));

        var stored = (await ReadAsync(fixture.Client)).Items.Single(entry => IdOf(entry) == id);
        Assert.Equal(book, stored.GetProperty("bookId").GetGuid());
        Assert.Equal("A marked passage", stored.GetProperty("text").GetString());
        Assert.Equal("Remember this", stored.GetProperty("note").GetString());
        Assert.Equal("blue", stored.GetProperty("color").GetString());
        Assert.Equal("just before ", stored.GetProperty("before").GetString());
        Assert.Equal(3, stored.GetProperty("locator").GetProperty("spineIndex").GetInt32());
        Assert.False(stored.GetProperty("deleted").GetBoolean());
    }

    [Fact]
    public async Task The_newest_change_wins_and_a_retry_changes_nothing()
    {
        var book = await MakeBookAsync();
        var id = Guid.NewGuid();
        var at = DateTimeOffset.UtcNow.AddHours(-1);
        var first = Item(id, book, at: at);

        await SendAsync(fixture.Client, first);
        var (_, cursor) = await ReadAsync(fixture.Client);

        Assert.Equal("stored", Status((await SendAsync(fixture.Client, first))[0]));
        Assert.DoesNotContain((await ReadAsync(fixture.Client, cursor)).Items, entry => IdOf(entry) == id);

        var newer = Item(id, book, at: at.AddMinutes(10));
        newer["note"] = "Later";
        Assert.Equal("stored", Status((await SendAsync(fixture.Client, newer))[0]));

        var older = Item(id, book, at: at.AddMinutes(5));
        older["note"] = "Earlier, but sent last";
        var result = (await SendAsync(fixture.Client, older))[0];
        Assert.Equal("superseded", Status(result));
        Assert.Equal("Later", result.GetProperty("highlight").GetProperty("note").GetString());
    }

    [Fact]
    public async Task A_deletion_reaches_other_devices_as_a_tombstone_without_the_words()
    {
        var book = await MakeBookAsync();
        var id = Guid.NewGuid();
        var item = Item(id, book);
        item["note"] = "private";
        await SendAsync(fixture.Client, item);
        var (_, cursor) = await ReadAsync(fixture.Client);

        Assert.Equal("stored", Status((await SendAsync(fixture.Client, new { id, deleted = true }))[0]));
        // Again, as a retry.
        Assert.Equal("stored", Status((await SendAsync(fixture.Client, new { id, deleted = true }))[0]));

        var tombstone = (await ReadAsync(fixture.Client, cursor)).Items.Single(entry => IdOf(entry) == id);
        Assert.True(tombstone.GetProperty("deleted").GetBoolean());
        Assert.Equal("", tombstone.GetProperty("text").GetString());
        Assert.Equal(JsonValueKind.Null, tombstone.GetProperty("note").ValueKind);

        // A device seeing the list for the first time has nothing to delete.
        Assert.DoesNotContain((await ReadAsync(fixture.Client)).Items, entry => IdOf(entry) == id);
    }

    [Fact]
    public async Task Paging_sees_every_highlight_once()
    {
        var book = await MakeBookAsync();
        var ids = Enumerable.Range(0, 7).Select(_ => Guid.NewGuid()).ToArray();
        await SendAsync(fixture.Client, [.. ids.Select(id => (object)Item(id, book))]);

        var seen = (await ReadAsync(fixture.Client, size: 2)).Items.Select(IdOf).ToList();

        Assert.Equal(seen.Count, seen.Distinct().Count());
        Assert.All(ids, id => Assert.Contains(id, seen));
    }

    [Fact]
    public async Task Nobody_sees_or_touches_anyone_elses()
    {
        var book = await MakeBookAsync();
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, Item(id, book));
        using var stranger = fixture.ClientFor("highlight-stranger");

        Assert.Empty((await ReadAsync(stranger)).Items);
        Assert.Equal("not_found", Status((await SendAsync(stranger, new { id, deleted = true }))[0]));
        Assert.Equal("not_found", Status((await SendAsync(stranger, Item(id, book, "Mine now", DateTimeOffset.UtcNow)))[0]));
        Assert.Equal("not_found", Status((await SendAsync(stranger, Item(Guid.NewGuid(), book)))[0]));

        Assert.Equal("A marked passage",
            (await ReadAsync(fixture.Client)).Items.Single(entry => IdOf(entry) == id).GetProperty("text").GetString());
    }

    [Fact]
    public async Task One_bad_item_does_not_stop_the_others()
    {
        var book = await MakeBookAsync();
        var bad = Item(Guid.NewGuid(), book);
        bad["color"] = "mauve";
        var placeless = Item(Guid.NewGuid(), book);
        placeless.Remove("locator");

        var results = await SendAsync(fixture.Client, bad, placeless, Item(Guid.NewGuid(), book));

        Assert.Equal(["invalid", "invalid", "stored"], results.Select(Status));
        Assert.Contains("color", results[0].GetProperty("message").GetString());
    }

    [Theory]
    [InlineData("{}")]
    [InlineData("""{"items":null}""")]
    [InlineData("""{"items":[null]}""")]
    public async Task A_body_that_is_not_a_list_is_refused(string body)
    {
        using var content = new StringContent(body, System.Text.Encoding.UTF8, "application/json");
        using var response = await fixture.Client.PostAsync("/client/v1/highlights", content);
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    [Fact]
    public async Task A_rescan_brings_highlights_back_after_the_database_is_lost()
    {
        var book = await MakeBookAsync();
        var kept = Guid.NewGuid();
        var deleted = Guid.NewGuid();
        var item = Item(kept, book);
        item["note"] = "Survives";
        await SendAsync(fixture.Client, item, Item(deleted, book));
        await SendAsync(fixture.Client, new { id = deleted, deleted = true });
        var (_, cursor) = await ReadAsync(fixture.Client);

        using (var scope = fixture.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
            await db.Books.Where(row => row.Id == book).ExecuteDeleteAsync();
            Assert.False(await db.Highlights.AnyAsync(row => row.BookId == book));
            await scope.ServiceProvider.GetRequiredService<LibraryScanner>().ScanAsync(CancellationToken.None);
        }

        var all = (await ReadAsync(fixture.Client)).Items;
        Assert.Equal("Survives", all.Single(entry => IdOf(entry) == kept).GetProperty("note").GetString());
        Assert.DoesNotContain(all, entry => IdOf(entry) == deleted);
        // A device that was up to date before the loss is told again, not left behind.
        Assert.Contains((await ReadAsync(fixture.Client, cursor)).Items, entry => IdOf(entry) == kept);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Merging_books_moves_the_highlights_and_tells_devices(bool sharedWithSomeoneElse)
    {
        var target = await MakeBookAsync();
        var other = await MakeBookAsync();
        var id = Guid.NewGuid();
        var theirs = Guid.NewGuid();
        const string friend = "highlight-friend";
        await SendAsync(fixture.Client, Item(id, other));
        var (_, cursor) = await ReadAsync(fixture.Client);

        using (var scope = fixture.CreateScope())
        {
            if (sharedWithSomeoneElse)
            {
                await scope.ServiceProvider.GetRequiredService<ShelfService>().AddAsync(other, friend, CancellationToken.None);
                using var client = fixture.ClientFor(friend);
                Assert.Equal("stored", Status((await SendAsync(client, Item(theirs, other)))[0]));
            }

            var result = await scope.ServiceProvider.GetRequiredService<LibraryWriter>()
                .MergeAsync("dev", target, other, MergeKeep.Target, followOther: false, CancellationToken.None);
            Assert.True(result.Merged, result.Problem);
        }

        var moved = (await ReadAsync(fixture.Client, cursor)).Items.Single(entry => IdOf(entry) == id);
        Assert.Equal(target, moved.GetProperty("bookId").GetGuid());

        // A device that has not heard of the merge still edits the same highlight.
        var edit = Item(id, other, at: DateTimeOffset.UtcNow);
        edit["note"] = "After the merge";
        var edited = (await SendAsync(fixture.Client, edit))[0];
        Assert.Equal("stored", Status(edited));
        Assert.Equal(target, edited.GetProperty("highlight").GetProperty("bookId").GetGuid());

        if (sharedWithSomeoneElse)
        {
            using var client = fixture.ClientFor(friend);
            var left = Assert.Single((await ReadAsync(client)).Items);
            Assert.Equal(other, left.GetProperty("bookId").GetGuid());
        }

        using var after = fixture.CreateScope();
        await after.ServiceProvider.GetRequiredService<LibraryScanner>().ScanAsync(CancellationToken.None);
        Assert.Equal(target, (await ReadAsync(fixture.Client)).Items.Single(entry => IdOf(entry) == id).GetProperty("bookId").GetGuid());
    }

    [Fact]
    public async Task The_web_pages_show_a_note_as_text_and_can_change_it()
    {
        var book = await MakeBookAsync();
        var id = Guid.NewGuid();
        var item = Item(id, book, "<b>bold</b> claim");
        item["note"] = "<script>alert(1)</script>";
        await SendAsync(fixture.Client, item);

        foreach (var path in new[] { $"/Book/{book}", "/highlights" })
        {
            var html = await fixture.Client.GetStringAsync(path);
            Assert.Contains("&lt;b&gt;bold&lt;/b&gt; claim", html);
            Assert.DoesNotContain("<script>alert(1)</script>", html);
        }

        using var scope = fixture.CreateScope();
        var service = scope.ServiceProvider.GetRequiredService<HighlightService>();
        Assert.Null(await service.EditAsync("dev", id, "Changed on the web", "green", CancellationToken.None));
        Assert.NotNull(await service.EditAsync("highlight-stranger", id, "Not yours", "green", CancellationToken.None));

        var stored = (await ReadAsync(fixture.Client)).Items.Single(entry => IdOf(entry) == id);
        Assert.Equal("Changed on the web", stored.GetProperty("note").GetString());
        Assert.Equal("green", stored.GetProperty("color").GetString());
    }
}
