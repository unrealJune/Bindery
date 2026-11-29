using Bindery.Host.Data;
using Bindery.Host.Downloads;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Bindery.Host.Tests;

/// <summary>
/// The scheduler's backoff and per-source pause, read from real Jobs rows. The rules have
/// their own tests in the core; these check that rows map onto them correctly.
/// </summary>
/// <remarks>
/// The books here name a plugin that is not installed, so the running scheduler never picks
/// them up, and every job is finished, so the worker never does either.
/// </remarks>
[Collection(BinderyCollection.Name)]
public sealed class UpdateBackoffTests(BinderyFixture fixture)
{
    private const string Plugin = "not-installed";

    [Fact]
    public async Task Failed_checks_back_a_book_off_and_one_success_resets_it()
    {
        var host = $"backoff-{Guid.NewGuid():N}.example";
        using var scope = fixture.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        var health = scope.ServiceProvider.GetRequiredService<UpdateHealth>();
        var now = DateTimeOffset.UtcNow;

        var book = AddBook(db, host, "story", now.AddDays(-30));
        AddJob(db, book, JobStatus.Succeeded, null, now.AddDays(-3));
        AddJob(db, book, JobStatus.Failed, "network", now.AddHours(-31));
        AddJob(db, book, JobStatus.Cancelled, null, now.AddHours(-20));
        AddJob(db, book, JobStatus.Failed, "network", now.AddHours(-19));
        AddJob(db, book, JobStatus.Failed, "rate_limited", now.AddHours(-7));
        await db.SaveChangesAsync();

        try
        {
            var status = await health.ForBookAsync(book.Id, CancellationToken.None);
            Assert.NotNull(status);
            Assert.Equal(3, status.Failures);
            Assert.True(status.NextTry > now.AddHours(24));

            var sweep = await health.PlanAsync(new HashSet<string> { Plugin }, now, CancellationToken.None);
            Assert.DoesNotContain(sweep.Due, due => due.Id == book.Id);
            Assert.True(sweep.BackingOff >= 1);

            // A person's "Check source" that works clears the streak.
            AddJob(db, book, JobStatus.Unchanged, null, now.AddMinutes(-1));
            await db.SaveChangesAsync();

            var reset = await health.ForBookAsync(book.Id, CancellationToken.None);
            Assert.Equal(0, reset!.Failures);
        }
        finally
        {
            await RemoveAsync(db, host);
        }
    }

    [Fact]
    public async Task A_site_failing_across_books_pauses_its_scheduled_checks()
    {
        var host = $"blocked-{Guid.NewGuid():N}.example";
        using var scope = fixture.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        var health = scope.ServiceProvider.GetRequiredService<UpdateHealth>();
        var now = DateTimeOffset.UtcNow;

        for (var i = 0; i < 5; i++)
        {
            var failing = AddBook(db, host, $"story-{i}", now.AddDays(-30));
            AddJob(db, failing, JobStatus.Failed, "network", now.AddHours(-1 - i));
        }

        var untouched = AddBook(db, host, "untouched", now.AddDays(-30));
        await db.SaveChangesAsync();

        try
        {
            var status = await health.ForBookAsync(untouched.Id, CancellationToken.None);
            Assert.Equal(0, status!.Failures);
            Assert.NotNull(status.SourcePausedUntil);

            var sweep = await health.PlanAsync(new HashSet<string> { Plugin }, now, CancellationToken.None);
            Assert.DoesNotContain(sweep.Due, due => due.Id == untouched.Id);
            Assert.Contains($"{host} via {Plugin}", sweep.PausedSources);
        }
        finally
        {
            await RemoveAsync(db, host);
        }
    }

    private static BookEntity AddBook(BinderyDbContext db, string host, string slug, DateTimeOffset added)
    {
        var book = new BookEntity
        {
            Title = $"{host} {slug}",
            SortTitle = $"{host} {slug}",
            SourcePlugin = Plugin,
            SourceUrl = $"https://{host}/{slug}",
            AddedAt = added,
            DirectoryPath = $"{host}/{slug}"
        };

        db.Books.Add(book);
        return book;
    }

    private static void AddJob(BinderyDbContext db, BookEntity book, JobStatus status, string? code, DateTimeOffset at) =>
        db.Jobs.Add(new DownloadJobEntity
        {
            Url = book.SourceUrl!,
            PluginName = Plugin,
            BookId = book.Id,
            IsUpdate = true,
            Status = status,
            ErrorCode = code,
            CreatedAt = at,
            CompletedAt = at.AddMinutes(1)
        });

    private static async Task RemoveAsync(BinderyDbContext db, string host)
    {
        var prefix = $"https://{host}/";
        await db.Jobs.Where(job => job.Url.StartsWith(prefix)).ExecuteDeleteAsync();
        await db.Books.Where(book => book.SourceUrl!.StartsWith(prefix)).ExecuteDeleteAsync();
    }
}
