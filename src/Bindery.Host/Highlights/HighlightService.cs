using Bindery.Host.Data;
using Microsoft.EntityFrameworkCore;
using Rules = Bindery.Core.Highlights;

namespace Bindery.Host.Highlights;

public enum HighlightStatus
{
    Stored,
    Superseded,
    NotFound,
    Invalid
}

/// <summary>A highlight as a device sends it, before any rule has been applied.</summary>
public sealed record HighlightChange(
    Guid Id,
    Guid? BookId,
    string? Text,
    string? Note,
    string? Color,
    string? Before,
    string? After,
    string? Chapter,
    string? Href,
    int SpineIndex,
    double Progression,
    double TotalProgression,
    DateTimeOffset? CreatedAt,
    DateTimeOffset? ModifiedAt,
    bool Deleted);

public sealed record HighlightOutcome(Guid Id, HighlightStatus Status, HighlightEntity? Highlight = null, string? Message = null);

public sealed record HighlightPage(IReadOnlyList<HighlightEntity> Items, long Cursor, bool More);

/// <summary>
/// People's highlights and notes (docs/CLIENT-API.md §5).
/// </summary>
/// <remarks>
/// <para>
/// Every method that a person reaches takes the owner and filters by it. What a highlight may
/// contain and which version of one wins is <c>Bindery.Core.Highlights</c>; this class stores
/// the answer, in the book's <see cref="HighlightStore"/> file first and the index second.
/// </para>
/// <para>
/// Each change takes the next <c>Revision</c>, and a device asks for everything past the last
/// one it saw. Revisions start from the clock rather than from one, so a database rebuilt by
/// a rescan hands out numbers later than any a device remembers, and no device misses the
/// restored rows.
/// </para>
/// </remarks>
public sealed class HighlightService(BinderyDbContext db, HighlightStore store, ILogger<HighlightService> logger)
{
    public const int MaxBatch = 200;

    // Revisions must be handed out in the order they become visible, and the file is
    // read-modify-write. Taken after ShelfService's gate when both are held, never before.
    private static readonly SemaphoreSlim Gate = new(1, 1);

    /// <summary>The person's highlights changed after <paramref name="since"/>, oldest change first.</summary>
    public async Task<HighlightPage> ChangesAsync(string owner, long? since, int size, CancellationToken cancellationToken)
    {
        var mine = db.Highlights.AsNoTracking().Where(row => row.Owner == owner);

        // A cursor past everything here came from a database that no longer exists.
        if (since is { } cursor && cursor > (await mine.MaxAsync(row => (long?)row.Revision, cancellationToken) ?? 0))
        {
            since = null;
        }

        var rows = await mine
            .Where(row => since == null ? !row.Deleted : row.Revision > since)
            .OrderBy(row => row.Revision)
            .Take(size + 1)
            .ToListAsync(cancellationToken);

        var more = rows.Count > size;

        if (more)
        {
            rows.RemoveAt(size);
        }

        return new HighlightPage(rows, rows.Count > 0 ? rows[^1].Revision : since ?? 0, more);
    }

    /// <summary>What to show for one book, in reading order. Empty when it is not on their shelf.</summary>
    public async Task<IReadOnlyList<HighlightEntity>> ForBookAsync(string owner, Guid bookId, CancellationToken cancellationToken) =>
        await Visible(owner)
            .Where(row => row.BookId == bookId)
            .OrderBy(row => row.SpineIndex)
            .ThenBy(row => row.Progression)
            .ThenBy(row => row.CreatedAt)
            .ToListAsync(cancellationToken);

    /// <summary>Every highlight on the person's shelf, newest first, with its book.</summary>
    public async Task<(IReadOnlyList<HighlightEntity> Items, int Total)> RecentAsync(
        string owner, string? query, int page, int size, CancellationToken cancellationToken)
    {
        var rows = Visible(owner);

        if (!string.IsNullOrWhiteSpace(query))
        {
            var pattern = $"%{query.Trim().Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_")}%";
            rows = rows.Where(row =>
                EF.Functions.Like(row.Text, pattern, "\\")
                || EF.Functions.Like(row.Note!, pattern, "\\")
                || EF.Functions.Like(row.Book.Title, pattern, "\\"));
        }

        var total = await rows.CountAsync(cancellationToken);
        var items = await rows
            .Include(row => row.Book)
            .OrderByDescending(row => row.CreatedAt)
            .ThenBy(row => row.Id)
            .Skip(page * size)
            .Take(size)
            .ToListAsync(cancellationToken);

        return (items, total);
    }

    private IQueryable<HighlightEntity> Visible(string owner) =>
        db.Highlights.AsNoTracking()
            .Where(row => row.Owner == owner && !row.Deleted && row.Book.Shelf.Any(entry => entry.Owner == owner));

    /// <summary>Applies a batch of changes, answering each on its own.</summary>
    public async Task<IReadOnlyList<HighlightOutcome>> ApplyAsync(
        string owner, IReadOnlyList<HighlightChange> changes, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            var ids = changes.Select(change => change.Id).Distinct().ToList();
            var known = await db.Highlights.Where(row => ids.Contains(row.Id)).ToDictionaryAsync(row => row.Id, cancellationToken);

            var bookIds = changes.Where(change => change.BookId is not null).Select(change => change.BookId!.Value).Distinct().ToList();
            var shelved = (await db.Shelves
                .Where(entry => entry.Owner == owner && bookIds.Contains(entry.BookId))
                .Select(entry => entry.BookId)
                .ToListAsync(cancellationToken)).ToHashSet();

            var next = await NextRevisionAsync(cancellationToken);
            var touched = new HashSet<Guid>();
            var outcomes = new List<HighlightOutcome>(changes.Count);

            foreach (var change in changes)
            {
                var row = known.GetValueOrDefault(change.Id);
                var outcome = Apply(owner, change, row, shelved);

                if (outcome is { Status: HighlightStatus.Stored, Highlight: { } changed } && db.Entry(changed).State != EntityState.Unchanged)
                {
                    changed.Revision = next++;
                    known[changed.Id] = changed;
                    touched.Add(changed.BookId);
                }

                outcomes.Add(outcome);
            }

            await CommitAsync(touched, cancellationToken);
            return outcomes;
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>Changes the note and color from the web. Null when done, otherwise why not.</summary>
    public async Task<string?> EditAsync(string owner, Guid id, string? note, string? color, CancellationToken cancellationToken)
    {
        var row = await db.Highlights.AsNoTracking()
            .FirstOrDefaultAsync(candidate => candidate.Id == id && candidate.Owner == owner && !candidate.Deleted, cancellationToken);

        if (row is null)
        {
            return "That highlight is gone.";
        }

        var outcome = (await ApplyAsync(owner, [new HighlightChange(
            id, row.BookId, row.Text, note, color ?? row.Color, row.Before, row.After, row.Chapter,
            row.Href, row.SpineIndex, row.Progression, row.TotalProgression, row.CreatedAt, null, false)], cancellationToken))[0];

        return outcome.Status == HighlightStatus.Stored ? null : outcome.Message ?? "That highlight changed in the meantime. Try again.";
    }

    public async Task<bool> DeleteAsync(string owner, Guid id, CancellationToken cancellationToken) =>
        (await ApplyAsync(owner, [new HighlightChange(
            id, null, null, null, null, null, null, null, null, 0, 0, 0, null, null, true)], cancellationToken))[0].Status == HighlightStatus.Stored;

    /// <summary>
    /// Moves highlights from one book to another that has absorbed it. With an
    /// <paramref name="owner"/>, only that person's: the other book is staying for others.
    /// </summary>
    public async Task MoveAsync(Guid from, Guid to, string? owner, string toDirectory, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            var rows = await db.Highlights
                .Where(row => row.BookId == from && (owner == null || row.Owner == owner))
                .ToListAsync(cancellationToken);
            var next = await NextRevisionAsync(cancellationToken);

            foreach (var row in rows)
            {
                row.BookId = to;
                row.Revision = next++;
            }

            await MirrorAsync(to, toDirectory, cancellationToken);

            if (rows.Count > 0)
            {
                await CommitAsync([from], cancellationToken);
            }
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>
    /// Brings a book's index rows and its file back into agreement: what either has and the
    /// other lacks is copied across, and the newer of two versions wins. Called by a rescan.
    /// </summary>
    public async Task RestoreAsync(Guid bookId, string directory, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            await MirrorAsync(bookId, directory, cancellationToken);
            await db.SaveChangesAsync(cancellationToken);
        }
        finally
        {
            Gate.Release();
        }
    }

    // ------------------------------------------------------------ internals

    private HighlightOutcome Apply(string owner, HighlightChange change, HighlightEntity? row, IReadOnlySet<Guid> shelved)
    {
        if (change.Id == Guid.Empty)
        {
            return new(change.Id, HighlightStatus.Invalid, Message: "A highlight needs an id.");
        }

        // Someone else's highlight does not exist, as far as this person can tell.
        if ((row is not null && row.Owner != owner)
            || (row is null && (change.Deleted || change.BookId is not { } target || !shelved.Contains(target))))
        {
            return new(change.Id, HighlightStatus.NotFound);
        }

        var now = DateTimeOffset.UtcNow;
        var at = change.ModifiedAt is { } stated && stated < now ? stated.ToUniversalTime() : now;

        if (change.Deleted)
        {
            if (row!.Deleted)
            {
                return new(change.Id, HighlightStatus.Stored, row);
            }

            if (!Rules.decide(row.ModifiedAt, at, false).IsStore)
            {
                return new(change.Id, HighlightStatus.Superseded, row);
            }

            row.Deleted = true;
            row.Text = string.Empty;
            row.Note = row.Before = row.After = row.Chapter = null;
            row.ModifiedAt = at;
            return new(change.Id, HighlightStatus.Stored, row);
        }

        if (change.SpineIndex < 0 || !IsFraction(change.Progression) || !IsFraction(change.TotalProgression) || change.Href?.Length > 400)
        {
            return new(change.Id, HighlightStatus.Invalid, Message: "The locator is missing or out of range.");
        }

        var tidied = Rules.tidy(new Rules.Passage(
            change.Text ?? string.Empty, change.Note.ToOption(), change.Color ?? string.Empty,
            change.Before.ToOption(), change.After.ToOption(), change.Chapter.ToOption()));

        if (!tidied.TryGet(out var passage, out var problem))
        {
            return new(change.Id, HighlightStatus.Invalid, Message: problem);
        }

        if (row is null)
        {
            row = new HighlightEntity
            {
                Id = change.Id,
                Owner = owner,
                BookId = change.BookId!.Value,
                CreatedAt = change.CreatedAt is { } created && created < at ? created.ToUniversalTime() : at
            };
            db.Highlights.Add(row);
        }
        else
        {
            var same = !row.Deleted && row.Text == passage.Text && row.Note == passage.Note.OrNull()
                && row.Color == passage.Color && row.Before == passage.Before.OrNull() && row.After == passage.After.OrNull();
            var verdict = Rules.decide(row.ModifiedAt, at, same);

            if (!verdict.IsStore)
            {
                return new(change.Id, verdict.IsSuperseded ? HighlightStatus.Superseded : HighlightStatus.Stored, row);
            }
        }

        row.Deleted = false;
        row.Text = passage.Text;
        row.Note = passage.Note.OrNull();
        row.Color = passage.Color;
        row.Before = passage.Before.OrNull();
        row.After = passage.After.OrNull();
        row.Chapter = passage.Chapter.OrNull();
        row.Href = change.Href;
        row.SpineIndex = change.SpineIndex;
        row.Progression = change.Progression;
        row.TotalProgression = change.TotalProgression;
        row.ModifiedAt = at;
        return new(change.Id, HighlightStatus.Stored, row);
    }

    private static bool IsFraction(double value) => value is >= 0 and <= 1;

    private async Task<long> NextRevisionAsync(CancellationToken cancellationToken) =>
        Math.Max(
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            (await db.Highlights.MaxAsync(row => (long?)row.Revision, cancellationToken) ?? 0) + 1);

    /// <summary>Writes each book's file, then the index.</summary>
    private async Task CommitAsync(IReadOnlyCollection<Guid> bookIds, CancellationToken cancellationToken)
    {
        if (bookIds.Count > 0)
        {
            var directories = await db.Books.AsNoTracking()
                .Where(book => bookIds.Contains(book.Id))
                .ToDictionaryAsync(book => book.Id, book => book.DirectoryPath, cancellationToken);

            foreach (var (bookId, directory) in directories)
            {
                await MirrorAsync(bookId, directory, cancellationToken);
            }
        }

        await db.SaveChangesAsync(cancellationToken);
    }

    /// <summary>
    /// Writes a book's file from its rows, pending changes included. Anything the file has
    /// that no row knows — the index was rebuilt and not yet rescanned — is taken in first,
    /// so writing one highlight never drops the others. The caller saves.
    /// </summary>
    private async Task MirrorAsync(Guid bookId, string directory, CancellationToken cancellationToken)
    {
        // Tracked, so rows already changed in this unit of work come back as changed.
        await db.Highlights.Where(row => row.BookId == bookId).LoadAsync(cancellationToken);

        if (string.IsNullOrEmpty(directory))
        {
            return;
        }

        var filed = await store.ReadAsync(directory, cancellationToken);

        if (filed is null)
        {
            // Unreadable is not empty. Leave it for a person rather than write over it.
            return;
        }

        var ids = filed.Select(entry => entry.Id).ToList();
        await db.Highlights.Where(row => ids.Contains(row.Id)).LoadAsync(cancellationToken);
        var known = db.Highlights.Local.ToDictionary(row => row.Id);
        var next = await NextRevisionAsync(cancellationToken);
        next = Math.Max(next, known.Values.Select(row => row.Revision + 1).DefaultIfEmpty(0).Max());

        foreach (var entry in filed)
        {
            if (!known.TryGetValue(entry.Id, out var row))
            {
                row = new HighlightEntity { Id = entry.Id, BookId = bookId };
                known[entry.Id] = row;
                db.Highlights.Add(row);
            }
            else if (row.BookId != bookId || row.Owner != entry.Owner || row.ModifiedAt >= entry.ModifiedAt)
            {
                continue;
            }

            Take(row, entry);
            row.Revision = next++;
        }

        var rows = db.Highlights.Local
            .Where(row => row.BookId == bookId)
            .OrderBy(row => row.CreatedAt)
            .ThenBy(row => row.Id)
            .Select(ToStored)
            .ToList();

        if (rows.SequenceEqual(filed))
        {
            return;
        }

        try
        {
            await store.WriteAsync(directory, rows, cancellationToken);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // A full or read-only volume must not cost someone the note they just wrote: the
            // index keeps it, and the next change or rescan writes the file.
            logger.LogError(ex, "could not write the highlights file in {Directory}", directory);
        }
    }

    private static void Take(HighlightEntity row, StoredHighlight entry)
    {
        row.Owner = entry.Owner;
        row.Text = entry.Text;
        row.Note = entry.Note;
        row.Color = entry.Color;
        row.Before = entry.Before;
        row.After = entry.After;
        row.Chapter = entry.Chapter;
        row.Href = entry.Href;
        row.SpineIndex = entry.SpineIndex;
        row.Progression = entry.Progression;
        row.TotalProgression = entry.TotalProgression;
        row.CreatedAt = entry.CreatedAt;
        row.ModifiedAt = entry.ModifiedAt;
        row.Deleted = entry.Deleted;
    }

    private static StoredHighlight ToStored(HighlightEntity row) => new(
        row.Id, row.Owner, row.Text, row.Note, row.Color, row.Before, row.After, row.Chapter,
        row.Href, row.SpineIndex, row.Progression, row.TotalProgression, row.CreatedAt, row.ModifiedAt, row.Deleted);
}
