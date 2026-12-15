using System.Security.Cryptography;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;
using Rules = Bindery.Core.Readwise;

namespace Bindery.Host.Readwise;

public sealed record ReadwiseStatus(ReadwiseAccountEntity Account, int Sent, int Waiting);

/// <summary>
/// Copies people's highlights to their own Readwise accounts, for those who connect one.
/// </summary>
/// <remarks>
/// <para>
/// One way: Bindery's highlights are the originals, and nothing is read back into them. What
/// to do about each highlight is <c>Bindery.Core.Readwise</c>; this class knows which ones
/// changed, does it, and remembers it in <see cref="ReadwiseExportEntity"/>.
/// </para>
/// <para>
/// Every method a person reaches takes the owner and filters by it. The access token is
/// sealed to its owner, so a ciphertext copied onto someone else's row does not decrypt, and
/// it is never shown again or logged.
/// </para>
/// </remarks>
public sealed class ReadwiseService(
    BinderyDbContext db,
    ReadwiseClient client,
    IDataProtectionProvider protection,
    IOptions<BinderyOptions> options,
    ILogger<ReadwiseService> logger)
{
    // One request and its record at a time, so that disconnecting is final: nothing is sent
    // or written for an account after it has gone.
    private static readonly SemaphoreSlim Gate = new(1, 1);

    private IDataProtector Protector(string owner) => protection.CreateProtector("Bindery.Readwise.v1", owner);

    public bool Enabled => options.Value.Readwise.Enabled;

    public async Task<ReadwiseStatus?> StatusAsync(string owner, CancellationToken cancellationToken)
    {
        var account = await db.ReadwiseAccounts.AsNoTracking().FirstOrDefaultAsync(row => row.Owner == owner, cancellationToken);

        return account is null ? null : new ReadwiseStatus(
            account,
            await db.ReadwiseExports.CountAsync(row => row.Owner == owner && row.RemoteId != null && !row.Gone, cancellationToken),
            await Waiting(owner).CountAsync(cancellationToken));
    }

    /// <summary>Connects an account, or replaces its token. Null when done, otherwise why not.</summary>
    public async Task<string?> ConnectAsync(string owner, string? pasted, CancellationToken cancellationToken)
    {
        if (!Enabled)
        {
            return "Readwise is switched off on this server.";
        }

        if (Rules.tidyToken(pasted!).OrNull() is not { } token)
        {
            return "That does not look like a Readwise access token.";
        }

        var verdict = (await client.VerifyAsync(token, cancellationToken)).Verdict;

        if (!verdict.IsAccepted)
        {
            return verdict.IsRefused
                ? "Readwise did not accept that token. Copy it again from readwise.io/access_token."
                : "Readwise could not be reached just now. Try again in a few minutes.";
        }

        await Gate.WaitAsync(cancellationToken);

        try
        {
            var account = await db.ReadwiseAccounts.FirstOrDefaultAsync(row => row.Owner == owner, cancellationToken);

            if (account is null)
            {
                account = new ReadwiseAccountEntity { Owner = owner, ConnectedAt = DateTimeOffset.UtcNow };
                db.ReadwiseAccounts.Add(account);
            }

            account.ProtectedToken = Protector(owner).Protect(token);
            account.NeedsAttention = false;
            account.Failures = 0;
            account.NextAttemptAt = null;
            await db.SaveChangesAsync(cancellationToken);
        }
        finally
        {
            Gate.Release();
        }

        logger.LogInformation("a Readwise account was connected");
        return null;
    }

    /// <summary>
    /// Forgets the token and what was sent. What is at Readwise stays there: it is the
    /// person's, and connecting again finds it rather than doubling it.
    /// </summary>
    public async Task DisconnectAsync(string owner, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            await db.ReadwiseExports.Where(row => row.Owner == owner).ExecuteDeleteAsync(cancellationToken);
            await db.ReadwiseAccounts.Where(row => row.Owner == owner).ExecuteDeleteAsync(cancellationToken);
            db.ChangeTracker.Clear();
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>Who has something to send and may try now.</summary>
    public async Task<IReadOnlyList<string>> DueAsync(DateTimeOffset now, CancellationToken cancellationToken) =>
        await db.ReadwiseAccounts
            .Where(account => !account.NeedsAttention && (account.NextAttemptAt == null || account.NextAttemptAt <= now))
            .OrderBy(account => account.LastSyncAt)
            .Select(account => account.Owner)
            .ToListAsync(cancellationToken);

    /// <summary>Sends what changed, up to the configured number. Returns how many were dealt with.</summary>
    public async Task<int> SyncAsync(string owner, CancellationToken cancellationToken)
    {
        var settings = options.Value.Readwise;
        var ids = await Waiting(owner)
            .OrderBy(row => row.Revision)
            .Select(row => row.Id)
            .Take(Math.Max(1, settings.MaxPerSweep))
            .ToListAsync(cancellationToken);

        var done = 0;

        foreach (var id in ids)
        {
            await Gate.WaitAsync(cancellationToken);

            try
            {
                db.ChangeTracker.Clear();
                var account = await db.ReadwiseAccounts.FirstOrDefaultAsync(row => row.Owner == owner, cancellationToken);

                if (account is null || account.NeedsAttention || !await StepAsync(account, id, cancellationToken))
                {
                    return done;
                }
            }
            finally
            {
                Gate.Release();
            }

            done++;

            if (settings.RequestSpacing > TimeSpan.Zero)
            {
                await Task.Delay(settings.RequestSpacing, cancellationToken);
            }
        }

        if (ids.Count > 0)
        {
            await db.ReadwiseAccounts.Where(row => row.Owner == owner)
                .ExecuteUpdateAsync(set => set
                    .SetProperty(row => row.LastSyncAt, DateTimeOffset.UtcNow)
                    .SetProperty(row => row.Failures, 0)
                    .SetProperty(row => row.NextAttemptAt, (DateTimeOffset?)null), cancellationToken);
        }

        return done;
    }

    // ------------------------------------------------------------ internals

    /// <summary>
    /// Highlights whose copy is not what it should be. Says the same as <c>Readwise.next</c>,
    /// for the database to answer; that function still decides what is done.
    /// </summary>
    private IQueryable<HighlightEntity> Waiting(string owner) =>
        db.Highlights.AsNoTracking().Where(row => row.Owner == owner
            && (db.ReadwiseExports.Any(copy => copy.HighlightId == row.Id && copy.Owner == owner)
                ? db.ReadwiseExports.Any(copy => copy.HighlightId == row.Id && copy.Owner == owner && !copy.Gone && copy.Revision != row.Revision
                    && (copy.RemoteId != null || (!row.Deleted && row.Book.Shelf.Any(entry => entry.Owner == owner))))
                : !row.Deleted && row.Book.Shelf.Any(entry => entry.Owner == owner)));

    /// <summary>Brings one copy up to date. False when the rest should wait.</summary>
    private async Task<bool> StepAsync(ReadwiseAccountEntity account, Guid id, CancellationToken cancellationToken)
    {
        var row = await db.Highlights.AsNoTracking()
            .Include(highlight => highlight.Book).ThenInclude(book => book.Authors).ThenInclude(link => link.Author)
            .Include(highlight => highlight.Book).ThenInclude(book => book.Shelf)
            .AsSplitQuery()
            .FirstOrDefaultAsync(highlight => highlight.Id == id && highlight.Owner == account.Owner, cancellationToken);

        if (row is null)
        {
            return true;
        }

        var copy = await db.ReadwiseExports.FirstOrDefaultAsync(export => export.HighlightId == id && export.Owner == account.Owner, cancellationToken);
        var step = Rules.next(
            new Rules.Current(row.Revision, row.Deleted, row.Book.Shelf.Any(entry => entry.Owner == account.Owner)),
            (copy is null ? null : new Rules.Copy(copy.Revision, copy.RemoteId.ToValueOption(), copy.Gone)).ToOption());

        if (step.IsNothing)
        {
            return true;
        }

        if (Token(account) is not { } token)
        {
            return await StopAsync(account, cancellationToken);
        }

        if (copy is null)
        {
            copy = new ReadwiseExportEntity { HighlightId = id, Owner = account.Owner };
            db.ReadwiseExports.Add(copy);
        }

        var (verdict, retryAfter) = step switch
        {
            Rules.Step.Update update => await UpdateAsync(token, update.remoteId, row, copy, cancellationToken),
            Rules.Step.Remove remove => await RemoveAsync(token, remove.remoteId, copy, cancellationToken),
            _ => await CreateAsync(token, row, copy, cancellationToken)
        };

        if (verdict.IsRefused)
        {
            return await StopAsync(account, cancellationToken);
        }

        if (verdict.IsLater)
        {
            // Nothing is known to have changed there, unless the copy already learned its id.
            if (copy.RemoteId is null && db.Entry(copy).State == EntityState.Added)
            {
                db.Entry(copy).State = EntityState.Detached;
            }

            account.Failures++;
            account.NextAttemptAt = DateTimeOffset.UtcNow + Rules.wait(account.Failures, retryAfter.ToValueOption());
            await db.SaveChangesAsync(CancellationToken.None);
            logger.LogInformation("Readwise is not answering; trying again at {At}", account.NextAttemptAt);
            return false;
        }

        if (verdict.IsRejected)
        {
            logger.LogWarning("Readwise would not take highlight {Id}; it is tried again when it changes", id);
        }

        copy.Revision = row.Revision;
        // It has been done there: record it even if the host is stopping.
        await db.SaveChangesAsync(CancellationToken.None);
        return true;
    }

    private async Task<(Rules.Verdict, TimeSpan?)> CreateAsync(
        string token, HighlightEntity row, ReadwiseExportEntity copy, CancellationToken cancellationToken)
    {
        // Readwise files highlights by title and author. A book renamed here must not split in
        // two there, so a book keeps the name its first highlight was sent under.
        var first = await db.ReadwiseExports.AsNoTracking()
            .Where(export => export.Owner == copy.Owner && export.Title != ""
                && db.Highlights.Any(other => other.Id == export.HighlightId && other.BookId == row.BookId))
            .OrderBy(export => export.HighlightId)
            .Select(export => new { export.Title, export.Author })
            .FirstOrDefaultAsync(cancellationToken);

        copy.Title = first?.Title ?? Rules.title(row.Book.Title);
        copy.Author = first is not null ? first.Author : Rules.author(row.Book.Authors.OrderBy(link => link.Order).Select(link => link.Author.Name)).OrNull();

        var created = await client.CreateAsync(
            token,
            new ReadwiseHighlight(row.Text, copy.Title, copy.Author, row.Note, Rules.location(row.SpineIndex, row.Progression), row.CreatedAt),
            cancellationToken);

        if (!created.Verdict.IsAccepted)
        {
            return (created.Verdict, created.RetryAfter);
        }

        var existed = created.Value!.Id is null;
        copy.RemoteId = created.Value.Id;

        if (existed && created.Value.BookId is { } bookId)
        {
            // It was there already, from before: ask which one it is.
            var found = await client.FindAsync(token, bookId, row.Text, cancellationToken);

            if (!found.Verdict.IsAccepted)
            {
                return (found.Verdict.IsRefused ? found.Verdict : Rules.Verdict.Later, found.RetryAfter);
            }

            copy.RemoteId = found.Value;
        }

        // Creating takes no color, and leaves an existing highlight's note as it was.
        return copy.RemoteId is { } remote && (existed || row.Color != Bindery.Core.Highlights.defaultColor)
            ? await UpdateAsync(token, remote, row, copy, cancellationToken)
            : (created.Verdict, null);
    }

    private async Task<(Rules.Verdict, TimeSpan?)> UpdateAsync(
        string token, long remoteId, HighlightEntity row, ReadwiseExportEntity copy, CancellationToken cancellationToken)
    {
        var answer = await client.UpdateAsync(
            token, remoteId, row.Text, row.Note, row.Color, Rules.location(row.SpineIndex, row.Progression), cancellationToken);
        copy.Gone = answer.Verdict.IsMissing;
        return (answer.Verdict, answer.RetryAfter);
    }

    private async Task<(Rules.Verdict, TimeSpan?)> RemoveAsync(
        string token, long remoteId, ReadwiseExportEntity copy, CancellationToken cancellationToken)
    {
        // The same words marked twice in one book are one highlight at Readwise. It goes when
        // the last of them does.
        var shared = await db.ReadwiseExports.AnyAsync(
            export => export.Owner == copy.Owner && export.RemoteId == remoteId && export.HighlightId != copy.HighlightId && !export.Gone,
            cancellationToken);

        if (!shared)
        {
            var answer = await client.DeleteAsync(token, remoteId, cancellationToken);

            if (!answer.Verdict.IsAccepted && !answer.Verdict.IsMissing)
            {
                return (answer.Verdict, answer.RetryAfter);
            }
        }

        // Should the highlight come back, it is a new one as far as Readwise is concerned.
        copy.RemoteId = null;
        return (Rules.Verdict.Accepted, null);
    }

    private string? Token(ReadwiseAccountEntity account)
    {
        try
        {
            return Protector(account.Owner).Unprotect(account.ProtectedToken);
        }
        catch (CryptographicException)
        {
            return null;
        }
    }

    private async Task<bool> StopAsync(ReadwiseAccountEntity account, CancellationToken cancellationToken)
    {
        foreach (var added in db.ChangeTracker.Entries<ReadwiseExportEntity>().Where(entry => entry.State == EntityState.Added).ToList())
        {
            added.State = EntityState.Detached;
        }

        account.NeedsAttention = true;
        await db.SaveChangesAsync(cancellationToken);
        logger.LogWarning("a Readwise token is no longer accepted; waiting for its owner");
        return false;
    }
}
