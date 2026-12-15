using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Bindery.Host.Library;
using Bindery.Host.Security;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>Every way something a person wrote could be lost, and that it is not.</summary>
[Collection(BinderyCollection.Name)]
public sealed class KeptHighlightTests(BinderyFixture fixture)
{
    private const string Me = "dev";
    private static int _work;

    private static string NextUrl() => $"https://stub.invalid/works/{Interlocked.Increment(ref _work) + 97000}";

    private async Task<Guid> DownloadAsync(string url, HttpClient? client = null)
    {
        using var enqueued = await (client ?? fixture.Client).PostAsJsonAsync("/api/downloads", new { url });
        var job = await fixture.WaitForJobAsync((await enqueued.Content.ReadFromJsonAsync<JsonElementJob>())!.Id);
        Assert.Equal("succeeded", job.Status);
        return job.BookId!.Value;
    }

    private static async Task<JsonElement> SendAsync(
        HttpClient client, Guid id, Guid? book, string text = "A passage", string? note = null, DateTimeOffset? at = null, bool deleted = false)
    {
        object item = deleted
            ? new { id, deleted, modifiedAt = at }
            : new
            {
                id, bookId = book, text, note, color = "blue", modifiedAt = at ?? DateTimeOffset.UtcNow.AddMinutes(-5),
                locator = new { href = "c3.xhtml", spineIndex = 3, progression = 0.5, totalProgression = 0.2 }
            };
        using var response = await client.PostAsJsonAsync("/client/v1/highlights", new { items = new[] { item } });
        return (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("results")[0];
    }

    private async Task<T> With<T>(Func<IServiceProvider, Task<T>> work)
    {
        using var scope = fixture.CreateScope();
        return await work(scope.ServiceProvider);
    }

    private Task<T> Service<T>(Func<HighlightService, Task<T>> work) => With(services => work(services.GetRequiredService<HighlightService>()));

    private async Task<List<KeptHighlight>> KeptAsync(Guid id, string owner = Me) =>
        [.. (await Service(service => service.KeptAsync(owner, 0, 10_000, CancellationToken.None))).Items.Where(item => item.Highlight.Id == id)];

    private Task<HighlightEntity?> RowAsync(Guid id) => With(services =>
        services.GetRequiredService<BinderyDbContext>().Highlights.AsNoTracking().FirstOrDefaultAsync(row => row.Id == id));

    private Task<ScanReport> ScanAsync() => With(services => services.GetRequiredService<LibraryScanner>().ScanAsync(CancellationToken.None));

    private string DirectoryOf(Guid book)
    {
        using var scope = fixture.CreateScope();
        return Path.Combine(fixture.LibraryPath, scope.ServiceProvider.GetRequiredService<BinderyDbContext>().Books.Single(row => row.Id == book).DirectoryPath);
    }

    private Task<string?> BringBackAsync(KeptHighlight kept, string owner = Me) =>
        Service(service => service.BringBackAsync(owner, kept.Entry, kept.Highlight.Id, CancellationToken.None));

    [Fact]
    public async Task A_deleted_highlight_can_be_brought_back_by_its_owner_only()
    {
        var book = await DownloadAsync(NextUrl());
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, id, book, "Deleted by mistake", "And its note");
        await SendAsync(fixture.Client, id, null, deleted: true);

        var kept = Assert.Single(await KeptAsync(id));
        Assert.Equal((KeptBecause.Deleted, "And its note"), (kept.Because, kept.Highlight.Note));
        Assert.Empty(await KeptAsync(id, "kept-stranger"));
        Assert.NotNull(await BringBackAsync(kept, "kept-stranger"));
        Assert.Contains("Deleted by mistake", await fixture.Client.GetStringAsync("/highlights/kept"));

        Assert.Null(await BringBackAsync(kept));
        var row = await RowAsync(id);
        Assert.Equal((false, "Deleted by mistake", "And its note"), (row!.Deleted, row.Text, row.Note));
        Assert.Empty(await KeptAsync(id));
    }

    [Fact]
    public async Task An_edit_keeps_the_words_it_replaced_and_a_color_keeps_nothing()
    {
        var book = await DownloadAsync(NextUrl());
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, id, book);
        await SendAsync(fixture.Client, id, book, note: "First thought", at: DateTimeOffset.UtcNow.AddMinutes(-4));
        Assert.Empty(await KeptAsync(id));
        Assert.Null(await Service(service => service.EditAsync(Me, id, "First thought", "pink", CancellationToken.None)));
        Assert.Empty(await KeptAsync(id));

        Assert.Null(await Service(service => service.EditAsync(Me, id, "Second thought", null, CancellationToken.None)));
        var first = Assert.Single(await KeptAsync(id));
        Assert.Equal((KeptBecause.Edited, "First thought"), (first.Because, first.Highlight.Note));

        // Going back swaps the two, so going back is never a loss either.
        Assert.Null(await BringBackAsync(first));
        Assert.Equal("First thought", (await RowAsync(id))!.Note);
        Assert.Equal("Second thought", Assert.Single(await KeptAsync(id)).Highlight.Note);
    }

    [Fact]
    public async Task The_losing_side_of_a_conflict_is_kept_once()
    {
        var book = await DownloadAsync(NextUrl());
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, id, book, note: "From the phone");
        var earlier = DateTimeOffset.UtcNow.AddHours(-1);

        for (var attempt = 0; attempt < 2; attempt++)
        {
            Assert.Equal("superseded", (await SendAsync(fixture.Client, id, book, note: "From the tablet", at: earlier)).GetProperty("status").GetString());
        }

        Assert.Equal((KeptBecause.Superseded, "From the tablet"), Assert.Single(await KeptAsync(id)) is var kept ? (kept.Because, kept.Highlight.Note) : default);
    }

    [Fact]
    public async Task A_withdrawn_book_comes_back_as_itself_with_everyones_highlights_and_places()
    {
        const string friend = "kept-friend";
        var url = NextUrl();
        var book = await DownloadAsync(url);
        var (mine, theirs, unsent) = (Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid());
        using var friendly = fixture.ClientFor(friend);
        await SendAsync(fixture.Client, mine, book, note: "Mine");

        var token = await With(async services =>
        {
            await services.GetRequiredService<ShelfService>().AddAsync(book, friend, CancellationToken.None);
            var issued = await services.GetRequiredService<FeedTokenService>().IssueAsync("Kept tablet", Me, CancellationToken.None);
            var db = services.GetRequiredService<BinderyDbContext>();
            db.ReadProgress.Add(new ReadProgressEntity { BookId = book, TokenId = issued.Entity.Id, Progress = "p", Percentage = 0.4 });
            await db.SaveChangesAsync();
            return issued.Entity.Id;
        });
        await SendAsync(friendly, theirs, book, note: "Theirs");

        // The friend lets go first, with a highlight in it; then the last person does.
        foreach (var owner in new[] { friend, Me })
        {
            Assert.True(await With(services => services.GetRequiredService<LibraryWriter>().DeleteAsync(book, owner, CancellationToken.None)));
        }

        Assert.Null(await RowAsync(mine));
        Assert.Equal("Theirs", Assert.Single(await KeptAsync(theirs, friend)).Highlight.Note);
        Assert.Contains("not on your shelf", await BringBackAsync(Assert.Single(await KeptAsync(mine))));
        Assert.Equal("not_found", (await SendAsync(fixture.Client, unsent, book)).GetProperty("status").GetString());

        Assert.Equal(book, await DownloadAsync(url));
        Assert.Equal("Mine", (await RowAsync(mine))!.Note);
        Assert.Equal("Theirs", (await RowAsync(theirs))!.Note);
        Assert.Empty(await KeptAsync(mine));
        // What a device could not send while the book was gone goes through unchanged.
        Assert.Equal("stored", (await SendAsync(fixture.Client, unsent, book)).GetProperty("status").GetString());
        Assert.Equal(0.4, await With(services => services.GetRequiredService<BinderyDbContext>().ReadProgress
            .Where(row => row.BookId == book && row.TokenId == token).Select(row => row.Percentage).SingleAsync()));
    }

    [Fact]
    public async Task The_same_file_uploaded_again_is_the_same_book()
    {
        var bytes = Encoding.UTF8.GetBytes($"%PDF-1.4 kept {Guid.NewGuid()}");
        var book = await UploadAsync(bytes);
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, id, book);
        await With(services => services.GetRequiredService<LibraryWriter>().DeleteAsync(book, Me, CancellationToken.None));

        Assert.Equal(book, await UploadAsync(bytes));
        Assert.Equal("A passage", (await RowAsync(id))!.Text);
    }

    private async Task<Guid> UploadAsync(byte[] bytes)
    {
        using var form = new MultipartFormDataContent { { new ByteArrayContent(bytes), "file", "kept.pdf" }, { new StringContent("Kept upload"), "title" } };
        using var response = await fixture.Client.PostAsync("/api/library/upload", form);
        response.EnsureSuccessStatusCode();
        return (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("id").GetGuid();
    }

    [Fact]
    public async Task A_book_folder_deleted_from_disk_takes_nothing_anyone_wrote_with_it()
    {
        var url = NextUrl();
        var book = await DownloadAsync(url);
        var id = Guid.NewGuid();
        await SendAsync(fixture.Client, id, book, note: "Still here");

        Directory.Delete(DirectoryOf(book), recursive: true);
        Assert.True((await ScanAsync()).Removed >= 1);
        Assert.Equal((KeptBecause.BookRemoved, "Still here"), Assert.Single(await KeptAsync(id)) is var kept ? (kept.Because, kept.Highlight.Note) : default);

        Assert.Equal(book, await DownloadAsync(url));
        Assert.Equal("Still here", (await RowAsync(id))!.Note);
    }

    [Fact]
    public async Task A_library_that_is_not_mounted_is_not_an_empty_one()
    {
        var book = await DownloadAsync(NextUrl());
        var aside = fixture.LibraryPath + "-unmounted";
        Directory.Move(fixture.LibraryPath, aside);

        try
        {
            Directory.CreateDirectory(fixture.LibraryPath);
            var report = await ScanAsync();
            Assert.Equal(0, report.Removed);
            Assert.Contains(report.Problems, problem => problem.Contains("Nothing was removed"));
            Assert.True(await With(services => services.GetRequiredService<BinderyDbContext>().Books.AnyAsync(row => row.Id == book)));
        }
        finally
        {
            Directory.Delete(fixture.LibraryPath, recursive: true);
            Directory.Move(aside, fixture.LibraryPath);
        }
    }

    [Fact]
    public async Task A_highlight_made_in_a_book_since_merged_lands_in_the_other()
    {
        var (target, other) = (await DownloadAsync(NextUrl()), await DownloadAsync(NextUrl()));
        var merge = await With(services => services.GetRequiredService<LibraryWriter>()
            .MergeAsync(Me, target, other, MergeKeep.Target, followOther: false, CancellationToken.None));
        Assert.True(merge.Merged, merge.Problem);

        var result = await SendAsync(fixture.Client, Guid.NewGuid(), other);
        Assert.Equal("stored", result.GetProperty("status").GetString());
        Assert.Equal(target, result.GetProperty("highlight").GetProperty("bookId").GetGuid());

        using var stranger = fixture.ClientFor("kept-stranger");
        Assert.Equal("not_found", (await SendAsync(stranger, Guid.NewGuid(), other)).GetProperty("status").GetString());
    }

    [Fact]
    public async Task Erasing_is_for_good_and_a_damaged_line_costs_only_itself()
    {
        var book = await DownloadAsync(NextUrl());
        var (erased, kept) = (Guid.NewGuid(), Guid.NewGuid());
        var history = Path.Combine(fixture.LibraryPath, HistoryStore.FileName);

        await SendAsync(fixture.Client, erased, book, "A secret best forgotten");
        await SendAsync(fixture.Client, erased, null, deleted: true);
        await File.AppendAllTextAsync(history, "{\"Id\":\"cut sho");
        await SendAsync(fixture.Client, kept, book);
        await SendAsync(fixture.Client, kept, null, deleted: true);

        var entry = Assert.Single(await KeptAsync(erased));
        await Service(async service => { await service.EraseAsync("kept-stranger", entry.Entry, erased, CancellationToken.None); return 0; });
        Assert.Single(await KeptAsync(erased));
        await Service(async service => { await service.EraseAsync(Me, entry.Entry, erased, CancellationToken.None); return 0; });

        Assert.Empty(await KeptAsync(erased));
        Assert.Single(await KeptAsync(kept));
        var text = await File.ReadAllTextAsync(history);
        Assert.DoesNotContain("A secret best forgotten", text);
        Assert.Contains("cut sho", text);
    }
}
