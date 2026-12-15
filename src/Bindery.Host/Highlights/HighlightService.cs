using Bindery.Core;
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

/// <summary>An earlier or deleted version of a highlight, as its owner sees it.</summary>
public sealed record KeptHighlight(Guid Entry, DateTimeOffset At, KeptBecause Because, KeptBook Book, StoredHighlight Highlight);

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
public sealed class HighlightService(BinderyDbContext db, HighlightStore store, HistoryStore history, ILogger<HighlightService> logger)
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

            var merged = await MergedAsync(bookIds, shelved, owner, cancellationToken);

            var next = await NextRevisionAsync(cancellationToken);
            var touched = new HashSet<Guid>();
            var replaced = new List<(KeptBecause Because, Guid BookId, StoredHighlight Highlight)>();
            var outcomes = new List<HighlightOutcome>(changes.Count);

            foreach (var sent in changes)
            {
                var row = known.GetValueOrDefault(sent.Id);
                var change = row is null && sent.BookId is { } gone && merged.TryGetValue(gone, out var survivor)
                    ? sent with { BookId = survivor }
                    : sent;
                var before = row is null ? null : ToStored(row);
                var outcome = Apply(owner, change, row, shelved);

                if (Lost(change, before, outcome) is { } lost)
                {
                    replaced.Add((lost.Because, outcome.Highlight!.BookId, lost.Highlight));
                }

                if (outcome is { Status: HighlightStatus.Stored, Highlight: { } changed } && db.Entry(changed).State != EntityState.Unchanged)
                {
                    changed.Revision = next++;
                    known[changed.Id] = changed;
                    touched.Add(changed.BookId);
                }

                outcomes.Add(outcome);
            }

            await KeepAsync(replaced, cancellationToken);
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

            // A device may still hold a highlight it made in the book that is going.
            if (await DescribeAsync(from, cancellationToken) is { } book)
            {
                await history.AppendAsync(
                    [new HistoryEntry(Guid.NewGuid(), DateTimeOffset.UtcNow, KeptBecause.BookMerged, book, [], MergedInto: to)], cancellationToken);
            }
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>
    /// Brings a book's index rows and its file back into agreement: what either has and the
    /// other lacks is copied across, and the newer of two versions wins. What was kept when
    /// the book last left the library comes back too. Called by a rescan, and whenever a book
    /// is filed that was not there before.
    /// </summary>
    public async Task RestoreAsync(Guid bookId, string directory, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            var returned = await ReturnAsync(bookId, cancellationToken);
            await MirrorAsync(bookId, directory, cancellationToken);
            await db.SaveChangesAsync(cancellationToken);

            if (returned.Count > 0)
            {
                // Only now: until the rows are saved, this is the only copy.
                await history.RewriteAsync(entry => returned.Contains(entry.Id) ? null : entry, cancellationToken);
                logger.LogInformation("{Book} is back, with what was kept for it", bookId);
            }
        }
        finally
        {
            Gate.Release();
        }
    }

    // ------------------------------------------------------------ history

    /// <summary>
    /// Keeps everything people have in a book that is about to leave the library: every
    /// owner's highlights, and every device's place. Throws when it cannot be written, and
    /// then the book must not be removed. The caller holds the shelf gate.
    /// </summary>
    public async Task KeepBookAsync(Guid bookId, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            if (await DescribeAsync(bookId, cancellationToken) is not { } book)
            {
                return;
            }

            var rows = await db.Highlights.AsNoTracking().Where(row => row.BookId == bookId).ToListAsync(cancellationToken);
            var positions = await db.ReadProgress.AsNoTracking()
                .Where(row => row.BookId == bookId)
                .Select(row => new KeptPosition(row.TokenId, row.Progress, row.Percentage, row.Device, row.DeviceId, row.UpdatedAt))
                .ToListAsync(cancellationToken);

            // Even with nothing in it: a device may hold a highlight it has yet to send, and
            // it goes by the book's id.
            await history.AppendAsync(
                [new HistoryEntry(Guid.NewGuid(), DateTimeOffset.UtcNow, KeptBecause.BookRemoved, book, [.. rows.Select(ToStored)], positions)],
                cancellationToken);
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>
    /// The id a book had when it was last here, so that filing it again makes it the same
    /// book to every device. Null when it was never here, or is here now.
    /// </summary>
    public async Task<Guid?> FormerIdAsync(
        IEnumerable<string?> sourceUrls, string? sourceId, IEnumerable<string?> files, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            var work = new WorkIdentity.Work(
                Guid.Empty, string.Empty, Array.Empty<string>().ToFSharpList(),
                sourceUrls.OfType<string>().ToFSharpList(), new[] { sourceId }.OfType<string>().ToFSharpList());
            var hashes = files.OfType<string>().ToHashSet(StringComparer.OrdinalIgnoreCase);

            foreach (var entry in (await history.ReadAsync(cancellationToken)).Reverse())
            {
                if (entry.Because == KeptBecause.BookRemoved
                    && (entry.Book.Files.Any(hashes.Contains) || IsSameSource(work, entry.Book))
                    && !await db.Books.AnyAsync(book => book.Id == entry.Book.Id, cancellationToken))
                {
                    return entry.Book.Id;
                }
            }

            return null;
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>What the person can bring back, newest first.</summary>
    public async Task<(IReadOnlyList<KeptHighlight> Items, int Total)> KeptAsync(string owner, int page, int size, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            var mine = Mine(await history.ReadAsync(cancellationToken), owner).OrderByDescending(kept => kept.At).ToList();
            return ([.. mine.Skip(page * size).Take(size)], mine.Count);
        }
        finally
        {
            Gate.Release();
        }
    }

    /// <summary>Makes a kept version the current one. Null when done, otherwise why not.</summary>
    public async Task<string?> BringBackAsync(string owner, Guid entry, Guid id, CancellationToken cancellationToken)
    {
        KeptHighlight? kept;
        Guid? book;

        await Gate.WaitAsync(cancellationToken);

        try
        {
            kept = Mine(await history.ReadAsync(cancellationToken), owner).FirstOrDefault(item => item.Entry == entry && item.Highlight.Id == id);

            if (kept is null)
            {
                return "That version is gone.";
            }

            book = await db.Highlights.AsNoTracking()
                .Where(row => row.Id == id && row.Owner == owner && row.Book.Shelf.Any(shelf => shelf.Owner == owner))
                .Select(row => (Guid?)row.BookId)
                .FirstOrDefaultAsync(cancellationToken)
                ?? await LikeliestAsync(owner, kept.Book, cancellationToken);
        }
        finally
        {
            Gate.Release();
        }

        if (book is null)
        {
            return $"{kept.Book.Title} is not on your shelf. Put it back and try again.";
        }

        var old = kept.Highlight;
        var outcome = (await ApplyAsync(owner, [new HighlightChange(
            old.Id, book, old.Text, old.Note, old.Color, old.Before, old.After, old.Chapter,
            old.Href, old.SpineIndex, old.Progression, old.TotalProgression, old.CreatedAt, null, false)], cancellationToken))[0];

        if (outcome.Status != HighlightStatus.Stored)
        {
            return outcome.Message ?? "That could not be brought back. Try again.";
        }

        await EraseAsync(owner, entry, id, cancellationToken);
        return null;
    }

    /// <summary>Erases one kept version for good, or with no <paramref name="entry"/> all of the person's.</summary>
    public async Task EraseAsync(string owner, Guid? entry, Guid? id, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);

        try
        {
            await history.RewriteAsync(kept =>
            {
                if (entry is not null && kept.Id != entry)
                {
                    return kept;
                }

                var left = kept.Highlights.Where(item => item.Owner != owner || (id is not null && item.Id != id)).ToList();

                if (left.Count == kept.Highlights.Count)
                {
                    return kept;
                }

                // A removed book's entry is still how the book is known when it comes back.
                return left.Count > 0 || kept.Because == KeptBecause.BookRemoved ? kept with { Highlights = left } : null;
            }, cancellationToken);
        }
        finally
        {
            Gate.Release();
        }
    }

    private static IEnumerable<KeptHighlight> Mine(IReadOnlyList<HistoryEntry> entries, string owner) =>
        from entry in entries
        from item in entry.Highlights
        where item.Owner == owner && !item.Deleted
        select new KeptHighlight(entry.Id, entry.At, entry.Because, entry.Book, item);

    private static bool IsSameSource(WorkIdentity.Work work, KeptBook book) =>
        WorkIdentity.likeness(work, ToWork(book)).OrNull() is { IsSameSource: true };

    private static WorkIdentity.Work ToWork(KeptBook book) => new(
        book.Id, book.Title, book.Authors.ToFSharpList(), book.SourceUrls.ToFSharpList(), book.SourceIds.ToFSharpList());

    /// <summary>The book on the person's shelf that a kept one was: they asked, so the likeliest will do.</summary>
    private async Task<Guid?> LikeliestAsync(string owner, KeptBook book, CancellationToken cancellationToken)
    {
        var shelf = await db.Books.AsNoTracking()
            .Where(candidate => candidate.Shelf.Any(entry => entry.Owner == owner))
            .Include(candidate => candidate.Authors).ThenInclude(link => link.Author)
            .Include(candidate => candidate.Sources)
            .AsSplitQuery()
            .ToListAsync(cancellationToken);

        if (shelf.Any(candidate => candidate.Id == book.Id))
        {
            return book.Id;
        }

        var found = WorkIdentity.duplicatesOf(ToWork(book), shelf.Select(candidate => ToWork(Describe(candidate))))
            .FirstOrDefault(match => WorkIdentity.LikenessModule.score(match.Item2) > 0.9);
        return found?.Item1.Id;
    }

    /// <summary>What a change would lose: the words it replaces, or its own when a newer change stands.</summary>
    private static (KeptBecause Because, StoredHighlight Highlight)? Lost(HighlightChange change, StoredHighlight? before, HighlightOutcome outcome)
    {
        if (before is null || outcome.Highlight is not { } now || now.Owner != before.Owner)
        {
            return null;
        }

        if (outcome.Status == HighlightStatus.Superseded && !change.Deleted && !string.IsNullOrWhiteSpace(change.Text)
            && Rules.losesWords(change.Text, change.Note.ToOption(), now.Text, now.Note.ToOption()))
        {
            return (KeptBecause.Superseded, before with
            {
                Text = change.Text, Note = change.Note, Color = change.Color ?? before.Color, Before = change.Before, After = change.After,
                Chapter = change.Chapter, Href = change.Href, SpineIndex = change.SpineIndex, Progression = change.Progression,
                TotalProgression = change.TotalProgression, ModifiedAt = change.ModifiedAt ?? before.ModifiedAt, Deleted = false
            });
        }

        if (outcome.Status != HighlightStatus.Stored || before.Deleted)
        {
            return null;
        }

        return now.Deleted ? (KeptBecause.Deleted, before)
            : Rules.losesWords(before.Text, before.Note.ToOption(), now.Text, now.Note.ToOption()) ? (KeptBecause.Edited, before)
            : null;
    }

    private async Task KeepAsync(
        IReadOnlyList<(KeptBecause Because, Guid BookId, StoredHighlight Highlight)> replaced, CancellationToken cancellationToken)
    {
        if (replaced.Count == 0)
        {
            return;
        }

        try
        {
            // A device that never heard the answer sends the same change again.
            var held = (await history.ReadAsync(cancellationToken)).SelectMany(entry => entry.Highlights).ToHashSet();
            var books = new Dictionary<Guid, KeptBook?>();
            var entries = new List<HistoryEntry>();

            foreach (var (because, bookId, highlight) in replaced)
            {
                if (!books.TryGetValue(bookId, out var book))
                {
                    books[bookId] = book = await DescribeAsync(bookId, cancellationToken);
                }

                if (book is not null && held.Add(highlight))
                {
                    entries.Add(new HistoryEntry(Guid.NewGuid(), DateTimeOffset.UtcNow, because, book, [highlight]));
                }
            }

            await history.AppendAsync(entries, cancellationToken);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // As with the book's own file: a full volume must not stop the change itself.
            logger.LogError(ex, "could not keep the earlier version of {Count} highlight(s)", replaced.Count);
        }
    }

    /// <summary>Which of these books, not on the person's shelf, were merged into one that is.</summary>
    private async Task<IReadOnlyDictionary<Guid, Guid>> MergedAsync(
        IReadOnlyList<Guid> bookIds, HashSet<Guid> shelved, string owner, CancellationToken cancellationToken)
    {
        var found = new Dictionary<Guid, Guid>();

        if (bookIds.All(shelved.Contains))
        {
            return found;
        }

        var merges = new Dictionary<Guid, Guid>();

        foreach (var entry in await history.ReadAsync(cancellationToken))
        {
            if (entry.MergedInto is { } into)
            {
                merges[entry.Book.Id] = into;
            }
        }

        foreach (var id in bookIds.Where(id => !shelved.Contains(id)))
        {
            var seen = new HashSet<Guid>();
            var at = id;

            while (seen.Add(at) && merges.TryGetValue(at, out var into))
            {
                at = into;
            }

            if (at != id && await db.Shelves.AnyAsync(entry => entry.Owner == owner && entry.BookId == at, cancellationToken))
            {
                found[id] = at;
                shelved.Add(at);
            }
        }

        return found;
    }

    /// <summary>Adds back, unsaved, what was kept when this book was removed. Returns the entries used.</summary>
    private async Task<HashSet<Guid>> ReturnAsync(Guid bookId, CancellationToken cancellationToken)
    {
        var entries = (await history.ReadAsync(cancellationToken))
            .Where(entry => entry.Because == KeptBecause.BookRemoved && entry.Book.Id == bookId)
            .ToList();

        if (entries.Count == 0)
        {
            return [];
        }

        // Newest first, so the latest of two versions is the one that is put back.
        var highlights = entries.SelectMany(entry => entry.Highlights).OrderByDescending(item => item.ModifiedAt).DistinctBy(item => item.Id).ToList();
        var ids = highlights.Select(item => item.Id).ToList();
        var present = (await db.Highlights.Where(row => ids.Contains(row.Id)).Select(row => row.Id).ToListAsync(cancellationToken)).ToHashSet();
        var next = await NextRevisionAsync(cancellationToken);

        foreach (var item in highlights.Where(item => !present.Contains(item.Id)))
        {
            var row = new HighlightEntity { Id = item.Id, BookId = bookId, Revision = next++ };
            Take(row, item);
            db.Highlights.Add(row);
        }

        var positions = entries.SelectMany(entry => entry.Positions ?? []).OrderByDescending(item => item.UpdatedAt).DistinctBy(item => item.TokenId).ToList();
        var tokens = positions.Select(item => item.TokenId).ToList();
        var live = await db.FeedTokens.Where(token => tokens.Contains(token.Id)).Select(token => token.Id).ToListAsync(cancellationToken);
        var placed = await db.ReadProgress.Where(row => row.BookId == bookId).Select(row => row.TokenId).ToListAsync(cancellationToken);

        foreach (var item in positions.Where(item => live.Contains(item.TokenId) && !placed.Contains(item.TokenId)))
        {
            db.ReadProgress.Add(new ReadProgressEntity
            {
                BookId = bookId, TokenId = item.TokenId, Progress = item.Progress, Percentage = item.Percentage,
                Device = item.Device, DeviceId = item.DeviceId, UpdatedAt = item.UpdatedAt
            });
        }

        return [.. entries.Select(entry => entry.Id)];
    }

    private async Task<KeptBook?> DescribeAsync(Guid bookId, CancellationToken cancellationToken) =>
        await db.Books.AsNoTracking()
            .Include(book => book.Authors).ThenInclude(link => link.Author)
            .Include(book => book.Sources)
            .Include(book => book.Files)
            .AsSplitQuery()
            .FirstOrDefaultAsync(book => book.Id == bookId, cancellationToken) is { } found ? Describe(found) : null;

    private static KeptBook Describe(BookEntity book) => new(
        book.Id,
        book.Title,
        [.. book.Authors.OrderBy(link => link.Order).Select(link => link.Author.Name)],
        [.. book.Sources.Select(source => source.Url).Append(book.SourceUrl).OfType<string>().Distinct()],
        [.. book.Sources.Select(source => source.SourceId).Append(book.SourceId).OfType<string>().Distinct()],
        [.. book.Files.Select(file => file.Sha256).OfType<string>().Where(hash => hash.Length > 0)]);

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
