using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using Bindery.Host.Data;
using Bindery.Host.Plugins;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>A host with the usual stub downloader and one supplement, "addon" (protocol §3.9).</summary>
public sealed class SupplementFixture : BinderyFixture
{
    protected override IReadOnlyList<string> SupplementPluginNames => ["addon"];

    public StubPlugin Addon => Extra["addon"];
}

[CollectionDefinition(Name)]
public sealed class SupplementCollection : ICollectionFixture<SupplementFixture>
{
    public const string Name = "bindery-supplements";
}

/// <summary>
/// Supplements: a plugin that adds to a book another plugin downloaded. The addon stub
/// recognises works 90–99 by pattern; any other stub work needs turning on by hand.
/// </summary>
/// <remarks>
/// Each test uses its own work number, so the shared fixture's library never couples them,
/// and resets the addon's switches before it starts.
/// </remarks>
[Collection(SupplementCollection.Name)]
public sealed class SupplementTests(SupplementFixture fixture)
{
    private static string StubUrl(int work) => $"https://stub.invalid/works/{work}";

    private StubPlugin Addon => fixture.Addon;

    [Fact]
    public async Task A_matching_supplement_replaces_the_download_with_what_it_returns()
    {
        Reset();

        var job = await DownloadAsync(StubUrl(91));
        Assert.Equal("succeeded", job.Status);
        Assert.Equal("stub", job.Plugin);

        var request = Assert.Single(Addon.SupplementRequests, body => body["url"]!.GetValue<string>() == StubUrl(91));
        Assert.Equal("stub", request["primary"]!.GetValue<string>());

        // The addon was handed the primary's file, byte for byte, and told its hash.
        var jobId = request["jobId"]!.GetValue<string>();
        Assert.Equal(Addon.BaseHashes[jobId], request["base"]!["sha256"]!.GetValue<string>());

        // What is filed is the supplement's file, not the base.
        var book = await BookAsync(job.BookId!.Value);
        Assert.Equal(Convert.ToHexString(SHA256.HashData(Addon.LastSupplemented!)).ToLowerInvariant(), await EpubShaAsync(book.Id));

        // Its metadata is laid over the primary's...
        Assert.Equal(3, book.Chapters);
        Assert.Contains(StubPlugin.SupplementedTag, book.Tags);

        // ...but it cannot change what the book is.
        Assert.Equal("stub", book.SourcePlugin);
        Assert.Equal(StubUrl(91), book.SourceUrl);

        var supplement = Assert.Single(await SupplementsAsync(book.Id));
        Assert.Equal("addon", supplement.Plugin);
        Assert.Equal("auto", supplement.Mode);
        Assert.True(supplement.MatchesAutomatically);
        Assert.NotNull(supplement.AppliedAt);
    }

    [Fact]
    public async Task A_supplement_that_does_not_match_is_never_called()
    {
        Reset();

        var job = await DownloadAsync(StubUrl(31));
        Assert.Equal("succeeded", job.Status);
        Assert.DoesNotContain(Addon.SupplementRequests, body => body["url"]!.GetValue<string>() == StubUrl(31));

        var book = await BookAsync(job.BookId!.Value);
        Assert.Equal(2, book.Chapters);

        var supplement = Assert.Single(await SupplementsAsync(book.Id));
        Assert.False(supplement.MatchesAutomatically);
        Assert.False(supplement.WillApply);
        Assert.Null(supplement.AppliedAt);
    }

    [Fact]
    public async Task On_is_the_manual_fallback_and_off_files_the_plain_download()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(32))).BookId!.Value;
        Assert.Equal(2, (await BookAsync(bookId)).Chapters);

        var on = await SetModeAsync(bookId, "on");
        Assert.Equal("succeeded", on.Status);
        Assert.Equal(3, (await BookAsync(bookId)).Chapters);
        Assert.NotNull(Assert.Single(await SupplementsAsync(bookId)).AppliedAt);

        // The mode is the library's, not the database's: a rescan from the sidecars keeps it.
        using (var scan = await fixture.Client.PostAsync("/api/library/scan", null))
        {
            Assert.Equal(HttpStatusCode.OK, scan.StatusCode);
        }

        Assert.Equal("on", Assert.Single(await SupplementsAsync(bookId)).Mode);

        var off = await SetModeAsync(bookId, "off");
        Assert.Equal("succeeded", off.Status);
        Assert.Equal(2, (await BookAsync(bookId)).Chapters);

        var after = Assert.Single(await SupplementsAsync(bookId));
        Assert.Equal("off", after.Mode);
        Assert.Null(after.AppliedAt);
    }

    [Fact]
    public async Task Off_wins_over_a_matching_pattern()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(92))).BookId!.Value;
        var requestsBefore = Addon.SupplementRequests.Count;

        Assert.Equal("succeeded", (await SetModeAsync(bookId, "off")).Status);
        Assert.Equal(requestsBefore, Addon.SupplementRequests.Count);
        Assert.Equal(2, (await BookAsync(bookId)).Chapters);
    }

    [Fact]
    public async Task A_supplement_that_declines_leaves_the_download_as_it_is()
    {
        Reset();
        Addon.DeclineSupplements = true;

        try
        {
            var job = await DownloadAsync(StubUrl(93));
            Assert.Equal("succeeded", job.Status);

            var book = await BookAsync(job.BookId!.Value);
            Assert.Equal(2, book.Chapters);
            Assert.Null(Assert.Single(await SupplementsAsync(book.Id)).AppliedAt);
        }
        finally
        {
            Addon.DeclineSupplements = false;
        }
    }

    [Fact]
    public async Task A_failing_supplement_on_a_new_book_files_the_download_without_it()
    {
        Reset();
        Addon.FailSupplements = true;

        try
        {
            var job = await DownloadAsync(StubUrl(94));
            Assert.Equal("succeeded", job.Status);
            Assert.Equal(2, (await BookAsync(job.BookId!.Value)).Chapters);
        }
        finally
        {
            Addon.FailSupplements = false;
        }
    }

    [Fact]
    public async Task A_failing_supplement_never_strips_what_it_added_before()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(95))).BookId!.Value;
        Assert.Equal(3, (await BookAsync(bookId)).Chapters);
        var hashBefore = await EpubShaAsync(bookId);

        await ForgetRecentJobsAsync(bookId);
        Addon.FailSupplements = true;

        try
        {
            // A hint forces a real fetch from the primary, so the supplement does run — and fail.
            using var hinted = await NotifyAsync("addon", StubUrl(95));
            Assert.Equal(HttpStatusCode.Accepted, hinted.StatusCode);
            var job = await fixture.WaitForJobAsync(Guid.Parse(hinted.Headers.Location!.ToString().Split('/').Last()));

            Assert.Equal("failed", job.Status);
            Assert.Contains("Stub Supplement", job.ErrorMessage);

            Assert.Equal(3, (await BookAsync(bookId)).Chapters);
            Assert.Equal(hashBefore, await EpubShaAsync(bookId));
        }
        finally
        {
            Addon.FailSupplements = false;
        }
    }

    [Fact]
    public async Task A_persons_refresh_of_a_supplemented_book_skips_known_updated()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(98))).BookId!.Value;

        using var refresh = await fixture.Client.PostAsync($"/api/books/{bookId}/refresh", null);
        var job = await fixture.WaitForJobAsync((await refresh.Content.ReadFromJsonAsync<JsonElementJob>())!.Id);

        // Protocol §3.9: someone pressed Update because the supplement has news the primary
        // cannot see. "Anything new since X?" would get "no" and keep it out.
        Assert.Equal("succeeded", job.Status);
        Assert.Null(fixture.Plugin.LastDownloadOptions?["knownUpdated"]);
    }

    [Fact]
    public async Task A_supplement_hint_updates_a_book_it_supplemented_and_skips_known_updated()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(96))).BookId!.Value;
        await ForgetRecentJobsAsync(bookId);

        using var accepted = await NotifyAsync("addon", StubUrl(96));
        Assert.Equal(HttpStatusCode.Accepted, accepted.StatusCode);

        var job = await fixture.WaitForJobAsync(Guid.Parse(accepted.Headers.Location!.ToString().Split('/').Last()));
        Assert.Equal("succeeded", job.Status);

        // The primary has nothing new by its own lights; asking "since X?" would have got
        // "unchanged" and the supplement's news would never have been merged.
        Assert.Null(fixture.Plugin.LastDownloadOptions?["knownUpdated"]);
        Assert.Equal(3, (await BookAsync(bookId)).Chapters);
    }

    [Fact]
    public async Task A_supplement_cannot_hint_about_a_book_it_never_supplemented()
    {
        Reset();

        var bookId = (await DownloadAsync(StubUrl(33))).BookId!.Value;
        await ForgetRecentJobsAsync(bookId);

        using var refused = await NotifyAsync("addon", StubUrl(33));
        Assert.Equal(HttpStatusCode.OK, refused.StatusCode);
        Assert.Contains("no filed book", await refused.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task A_supplement_only_plugin_is_not_offered_as_a_downloader()
    {
        var registry = fixture.Services.GetRequiredService<PluginRegistry>();

        Assert.True(registry.Find("addon")!.IsSupplementOnly);
        Assert.False(registry.Find("stub")!.IsSupplementOnly);

        // And routing never hands it a download, however its supplement patterns read.
        var resolver = fixture.Services.GetRequiredService<PluginResolver>();
        var resolved = await resolver.ResolveAsync(StubUrl(97), null, CancellationToken.None);
        Assert.Equal("stub", resolved!.Descriptor.Name);
    }

    [Fact]
    public async Task The_book_page_offers_setup_when_the_supplement_does_not_hold_the_book()
    {
        Reset();
        var bookId = (await DownloadAsync(StubUrl(35))).BookId!.Value;

        var html = await fixture.Client.GetStringAsync($"/Book/{bookId}");

        Assert.Contains("id=\"built-from\"", html);
        Assert.Contains("Stub Supplement", html);
        Assert.Contains("Not set up", html);
        // The suggested work, preselected, and the plugin's own setup field with its "None".
        Assert.Contains("value=\"w1\" checked", html);
        Assert.Contains("name=\"field:channel\"", html);
        Assert.Contains("<option value=\"\" selected=\"selected\">None</option>", html);
        // A secret setup field would be rendered back, so it never is.
        Assert.DoesNotContain("field:token", html);

        // The routing menus offer downloaders only.
        Assert.DoesNotContain("<option value=\"addon\">", html);
    }

    [Fact]
    public async Task Setting_a_book_up_registers_it_by_id_and_supplements_it_whatever_its_url()
    {
        Reset();
        // Work 41 is outside the addon's patterns: only setup can make it apply.
        var bookId = (await DownloadAsync(StubUrl(41))).BookId!.Value;
        Assert.DoesNotContain(Addon.SupplementRequests, body => body["url"]!.GetValue<string>() == StubUrl(41));
        await ForgetRecentJobsAsync(bookId);

        using var posted = await PostBookFormAsync(fixture.Client, bookId, "SetUp", new()
        {
            ["plugin"] = "addon",
            ["work"] = "w1",
            ["field:channel"] = "c1",
            ["field:token"] = "smuggled"
        });
        Assert.Equal(HttpStatusCode.Redirect, posted.StatusCode);

        var setup = Assert.Single(Addon.SetupRequests, body => body["book"]!.GetValue<string>() == bookId.ToString("D"));
        Assert.Equal("w1", setup["work"]!.GetValue<string>());
        Assert.Equal("c1", setup["values"]!["channel"]!.GetValue<string>());
        // Only the fields the plugin asked for go back to it.
        Assert.Null(setup["values"]!["token"]);
        Assert.Contains(StubUrl(41), setup["urls"]!.AsArray().Select(url => url!.GetValue<string>()));

        Assert.Equal("on", (await SupplementsAsync(bookId)).Single(view => view.Plugin == "addon").Mode);

        // The update it queued handed the book over by id, and the supplement added to it.
        var job = await QueuedJobAsync(posted);
        Assert.Equal("succeeded", job.Status);
        Assert.Contains(Addon.SupplementRequests, body => body["book"]?.GetValue<string>() == bookId.ToString("D"));

        var html = await fixture.Client.GetStringAsync($"/Book/{bookId}");
        Assert.Contains("Stub Work", html);
        Assert.Contains("Channel: #advance", html);
        Assert.Contains("Edit setup", html);
    }

    [Fact]
    public async Task A_supplement_may_name_a_book_it_was_set_up_for_by_id()
    {
        Reset();
        var bookId = (await DownloadAsync(StubUrl(45))).BookId!.Value;

        // Not set up: the id alone names nothing this supplement may refresh.
        await ForgetRecentJobsAsync(bookId);
        using (var refused = await NotifyAsync("addon", null, bookId.ToString("D")))
        {
            Assert.Equal(HttpStatusCode.OK, refused.StatusCode);
        }

        using (var posted = await PostBookFormAsync(fixture.Client, bookId, "SetUp", new() { ["plugin"] = "addon", ["work"] = "w1" }))
        {
            await QueuedJobAsync(posted);
        }

        await ForgetRecentJobsAsync(bookId);

        using var accepted = await NotifyAsync("addon", null, bookId.ToString("D"));
        Assert.Equal(HttpStatusCode.Accepted, accepted.StatusCode);

        // The stub downloader cannot use the id: a stranger's id is still nobody's book.
        await ForgetRecentJobsAsync(bookId);
        using var stranger = await NotifyAsync("stub", null, bookId.ToString("D"));
        Assert.NotEqual(HttpStatusCode.Accepted, stranger.StatusCode);
    }

    [Fact]
    public async Task A_hint_just_after_an_update_is_told_when_to_come_back_not_dropped()
    {
        Reset();
        var bookId = (await DownloadAsync(StubUrl(93))).BookId!.Value;

        // The download that filed it just ran: acting now would be inside the debounce.
        using var declined = await NotifyAsync("addon", StubUrl(93));
        Assert.Equal(HttpStatusCode.OK, declined.StatusCode);
        var body = await declined.Content.ReadFromJsonAsync<System.Text.Json.JsonElement>();
        Assert.False(body.GetProperty("accepted").GetBoolean());
        Assert.InRange(body.GetProperty("retryAfter").GetInt32(), 5, 3600);

        // Once the window has passed, the same hint is acted on.
        await ForgetRecentJobsAsync(bookId);
        using var accepted = await NotifyAsync("addon", StubUrl(93));
        Assert.Equal(HttpStatusCode.Accepted, accepted.StatusCode);
    }

    [Fact]
    public async Task A_member_cannot_set_a_book_up()
    {
        Reset();
        var member = fixture.ClientFor("supplement-member");
        using var enqueued = await member.PostAsJsonAsync("/api/downloads", new { url = StubUrl(42) });
        var bookId = (await fixture.WaitForJobAsync((await enqueued.Content.ReadFromJsonAsync<JsonElementJob>())!.Id)).BookId!.Value;

        var html = await member.GetStringAsync($"/Book/{bookId}");
        Assert.Contains("Not set up", html);
        Assert.DoesNotContain("handler=SetUp", html);

        using var posted = await PostBookFormAsync(member, bookId, "SetUp", new() { ["plugin"] = "addon", ["work"] = "w1" });
        Assert.NotEqual(HttpStatusCode.Redirect, posted.StatusCode);
        Assert.DoesNotContain(Addon.SetupRequests, body => body["book"]!.GetValue<string>() == bookId.ToString("D"));
    }

    [Fact]
    public async Task A_refused_setup_changes_nothing()
    {
        Reset();
        var bookId = (await DownloadAsync(StubUrl(43))).BookId!.Value;

        using var posted = await PostBookFormAsync(fixture.Client, bookId, "SetUp", new()
        {
            ["plugin"] = "addon", ["work"] = "", ["field:channel"] = "taken"
        });

        Assert.Equal(HttpStatusCode.Redirect, posted.StatusCode);
        Assert.Contains($"/Book/{bookId}", posted.Headers.Location!.ToString());
        Assert.False(Addon.Registered.ContainsKey(bookId.ToString("D")));
        Assert.NotEqual("on", (await SupplementsAsync(bookId)).Single(view => view.Plugin == "addon").Mode);
    }

    [Fact]
    public async Task A_supplement_that_does_not_answer_is_shown_as_not_responding()
    {
        Reset();
        var bookId = (await DownloadAsync(StubUrl(44))).BookId!.Value;
        Addon.FailStatus = true;

        try
        {
            var html = await fixture.Client.GetStringAsync($"/Book/{bookId}");
            Assert.Contains("Not responding", html);
            Assert.DoesNotContain("handler=SetUp", html);
        }
        finally
        {
            Addon.FailStatus = false;
        }
    }

    [Fact]
    public async Task Setting_a_mode_on_an_unknown_supplement_is_refused()
    {
        var bookId = (await DownloadAsync(StubUrl(34))).BookId!.Value;

        using var response = await fixture.Client.PutAsJsonAsync(
            $"/api/books/{bookId}/supplements/stub?fetch=false", new { mode = "on" });

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    // ------------------------------------------------------------ helpers

    private void Reset()
    {
        Addon.FailSupplements = false;
        Addon.DeclineSupplements = false;
        Addon.FailStatus = false;
    }

    /// <summary>The job a book-page post queued, from the ledger link it redirected to, once finished.</summary>
    private async Task<JsonElementJob> QueuedJobAsync(HttpResponseMessage posted)
    {
        var highlight = System.Text.RegularExpressions.Regex.Match(posted.Headers.Location?.ToString() ?? "", "highlight=([0-9a-f-]+)");
        Assert.True(highlight.Success, $"nothing was queued: {posted.StatusCode} {posted.Headers.Location}");
        return await fixture.WaitForJobAsync(Guid.Parse(highlight.Groups[1].Value));
    }

    /// <summary>Posts one of the book page's forms the way a browser would, antiforgery and all.</summary>
    private static async Task<HttpResponseMessage> PostBookFormAsync(
        HttpClient client, Guid bookId, string handler, Dictionary<string, string> fields)
    {
        using var page = await client.GetAsync($"/Book/{bookId}");
        var html = await page.Content.ReadAsStringAsync();
        var token = System.Text.RegularExpressions.Regex.Match(
            html, "name=\"__RequestVerificationToken\" type=\"hidden\" value=\"([^\"]+)\"").Groups[1].Value;
        // The client may already hold the antiforgery cookie, in which case none is re-issued.
        var cookie = page.Headers.TryGetValues("Set-Cookie", out var cookies)
            ? cookies.FirstOrDefault(header => header.StartsWith("bindery.antiforgery=", StringComparison.Ordinal))?.Split(';')[0]
            : null;

        fields["__RequestVerificationToken"] = token;
        var post = new HttpRequestMessage(HttpMethod.Post, $"/Book/{bookId}?handler={handler}")
        {
            Content = new FormUrlEncodedContent(fields)
        };
        if (cookie is not null)
        {
            post.Headers.Add("Cookie", cookie);
        }

        return await client.SendAsync(post);
    }

    private async Task<JsonElementJob> DownloadAsync(string url)
    {
        using var enqueued = await fixture.Client.PostAsJsonAsync("/api/downloads", new { url });
        Assert.Equal(HttpStatusCode.Created, enqueued.StatusCode);
        return await fixture.WaitForJobAsync((await enqueued.Content.ReadFromJsonAsync<JsonElementJob>())!.Id);
    }

    private async Task<JsonElementJob> SetModeAsync(Guid bookId, string mode)
    {
        using var response = await fixture.Client.PutAsJsonAsync($"/api/books/{bookId}/supplements/addon", new { mode });
        Assert.Equal(HttpStatusCode.Accepted, response.StatusCode);
        return await fixture.WaitForJobAsync((await response.Content.ReadFromJsonAsync<JsonElementJob>())!.Id);
    }

    private async Task<BookPayload> BookAsync(Guid bookId) =>
        (await fixture.Client.GetFromJsonAsync<BookPayload>($"/api/books/{bookId}"))!;

    private async Task<List<SupplementPayload>> SupplementsAsync(Guid bookId) =>
        (await fixture.Client.GetFromJsonAsync<List<SupplementPayload>>($"/api/books/{bookId}/supplements"))!;

    private async Task<HttpResponseMessage> NotifyAsync(string plugin, string? sourceUrl, string? book = null)
    {
        var token = fixture.Services.GetRequiredService<PluginNotifyTokens>().For(plugin);
        using var request = new HttpRequestMessage(HttpMethod.Post, "/bindery/v1/notify")
        {
            Content = JsonContent.Create(new { plugin, sourceUrl, reason = "test", book })
        };

        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return await fixture.Client.SendAsync(request);
    }

    private async Task<string> EpubShaAsync(Guid bookId)
    {
        using var scope = fixture.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        return (await db.BookFiles.SingleAsync(file => file.BookId == bookId && file.Format == "epub")).Sha256;
    }

    /// <summary>Backdates a book's jobs past the notification debounce.</summary>
    private async Task ForgetRecentJobsAsync(Guid bookId)
    {
        using var scope = fixture.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();

        foreach (var job in await db.Jobs.Where(job => job.BookId == bookId).ToListAsync())
        {
            job.CreatedAt = DateTimeOffset.UtcNow.AddDays(-1);
        }

        await db.SaveChangesAsync();
    }

    private sealed record BookPayload(
        Guid Id,
        string Title,
        int? Chapters,
        List<string> Tags,
        string? SourcePlugin,
        string? SourceUrl);

    private sealed record SupplementPayload(
        string Plugin,
        string Mode,
        bool MatchesAutomatically,
        bool WillApply,
        DateTimeOffset? AppliedAt);
}
