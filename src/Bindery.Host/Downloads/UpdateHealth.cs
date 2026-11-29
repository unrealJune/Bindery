using Bindery.Core;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Downloads;

/// <summary>A book the scheduler should check now.</summary>
public sealed record DueBook(Guid Id, string Title);

/// <summary>What one sweep should do, and what it is leaving alone.</summary>
public sealed record UpdateSweep(
    IReadOnlyList<DueBook> Due,
    int BackingOff,
    int HeldBySource,
    IReadOnlyList<string> PausedSources);

/// <summary>
/// Feeds <see cref="UpdatePolicy"/> from the Jobs table: which books the scheduler checks
/// this sweep, and where one book stands, for its page.
/// </summary>
/// <remarks>
/// Nothing is stored. The per-book backoff and the per-source pause are derived again from
/// past jobs every time, so the database stays rebuildable from a rescan. The rules live in
/// <see cref="UpdatePolicy"/>; this class only reads rows and maps them.
/// </remarks>
public sealed class UpdateHealth(BinderyDbContext db, IOptions<BinderyOptions> options)
{
    private UpdatePolicy.Policy Policy =>
        UpdatePolicy.defaults(options.Value.Updates.Interval, options.Value.Updates.MaxPerSweep);

    /// <summary>
    /// The books due now among those followed through a usable plugin, oldest check first.
    /// </summary>
    public async Task<UpdateSweep> PlanAsync(
        IReadOnlySet<string> usablePlugins,
        DateTimeOffset now,
        CancellationToken cancellationToken)
    {
        var rows = await db.Books
            .Where(book => book.SourceUrl != null && book.SourcePlugin != null)
            .Select(book => new { book.Id, book.Title, book.SourceUrl, book.SourcePlugin, book.AddedAt })
            .ToListAsync(cancellationToken);

        var books = rows
            .Where(row => usablePlugins.Contains(row.SourcePlugin!))
            .ToDictionary(row => row.Id);

        var jobs = await JobsAsync(db.Jobs, cancellationToken);

        var plan = UpdatePolicy.plan(
            Policy,
            now,
            books.Values.Select(row => new UpdatePolicy.Book(row.Id, row.SourcePlugin!, row.SourceUrl!, row.AddedAt)),
            jobs);

        return new UpdateSweep(
            [.. plan.Due.Select(id => new DueBook(id, books[id].Title))],
            plan.BackingOff,
            plan.HeldBySource,
            [.. plan.PausedSources.Select(source => $"{source.Host} via {source.Plugin}")]);
    }

    /// <summary>
    /// Where a book stands with the scheduler, or null when it is not scheduled at all: no
    /// followed source, or scheduled updates turned off.
    /// </summary>
    public async Task<UpdatePolicy.Status?> ForBookAsync(Guid bookId, CancellationToken cancellationToken)
    {
        if (!options.Value.Updates.Enabled)
        {
            return null;
        }

        var book = await db.Books
            .Where(candidate => candidate.Id == bookId && candidate.SourceUrl != null && candidate.SourcePlugin != null)
            .Select(candidate => new UpdatePolicy.Book(candidate.Id, candidate.SourcePlugin!, candidate.SourceUrl!, candidate.AddedAt))
            .FirstOrDefaultAsync(cancellationToken);

        if (book is null)
        {
            return null;
        }

        var own = await JobsAsync(db.Jobs.Where(job => job.BookId == bookId), cancellationToken);
        var fromSource = await JobsAsync(db.Jobs.Where(job => job.PluginName == book.Plugin), cancellationToken);

        return UpdatePolicy.status(Policy, DateTimeOffset.UtcNow, book, own, fromSource);
    }

    private static async Task<List<UpdatePolicy.Job>> JobsAsync(
        IQueryable<DownloadJobEntity> query,
        CancellationToken cancellationToken)
    {
        var rows = await query
            .Select(job => new { job.BookId, job.PluginName, job.Url, job.Status, job.ErrorCode, job.CreatedAt, job.CompletedAt })
            .ToListAsync(cancellationToken);

        return [.. rows.Select(row => new UpdatePolicy.Job(
            row.BookId.ToValueOption(),
            row.PluginName ?? string.Empty,
            row.Url,
            OutcomeOf(row.Status, row.ErrorCode),
            row.CreatedAt,
            row.CompletedAt ?? row.CreatedAt))];
    }

    private static UpdatePolicy.Outcome OutcomeOf(JobStatus status, string? code) => status switch
    {
        JobStatus.Queued or JobStatus.Running => UpdatePolicy.Outcome.Pending,
        JobStatus.Succeeded or JobStatus.Unchanged => UpdatePolicy.Outcome.Answered,
        JobStatus.Failed => UpdatePolicy.failed(code),
        _ => UpdatePolicy.Outcome.Cancelled,
    };
}
