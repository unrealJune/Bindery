using Bindery.Core;
using Bindery.Host.Data;
using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Library;

/// <summary>The row a sidecar was written onto, and whether it was created by this call.</summary>
public sealed record IndexedBook(BookEntity Book, bool WasNew);

/// <summary>
/// Writing a book's sidecar metadata into the index.
/// </summary>
/// <remarks>
/// Three paths file a book — a plugin download, an upload, and a rescan — and all three
/// have to produce the same rows, or "delete the database and rescan" stops being a
/// recovery path. That agreement is this class: they differ in how they get the files onto
/// disk and agree on what happens afterwards.
/// </remarks>
public sealed class BookIndexer(BinderyDbContext db, LibraryStore library, ILogger<BookIndexer> logger)
{
    /// <summary>The row a sidecar belongs to, matched by its own id or by where it sits.</summary>
    public Task<BookEntity?> FindForAsync(Guid id, string directoryPath, CancellationToken cancellationToken) =>
        db.Books
            .Include(book => book.Authors)
            .Include(book => book.Tags)
            .Include(book => book.Files)
            .Include(book => book.Shelf)
            .Include(book => book.Sources)
            .Include(book => book.Supplements)
            .FirstOrDefaultAsync(book => book.Id == id || book.DirectoryPath == directoryPath, cancellationToken);

    /// <summary>
    /// Indexes one book directory from the sidecar that describes it.
    /// </summary>
    /// <remarks>
    /// <paramref name="metadata"/> must already carry the placed files and cover path —
    /// what <see cref="LibraryStore.PlaceAsync"/> wrote, or what the sidecar on disk says.
    /// A file the sidecar lists but the volume does not have is logged and skipped: indexing
    /// what exists beats serving a zero-byte download.
    /// </remarks>
    public async Task<IndexedBook> IndexAsync(
        SidecarMetadata metadata,
        string directoryPath,
        BookEntity? existing,
        CancellationToken cancellationToken)
    {
        var book = existing;
        var isNew = book is null;

        if (book is null)
        {
            book = new BookEntity { Id = metadata.Id };
            db.Books.Add(book);
        }
        else
        {
            await LoadCollectionsAsync(book, cancellationToken);

            db.BookAuthors.RemoveRange(book.Authors);
            db.BookTags.RemoveRange(book.Tags);
            db.BookFiles.RemoveRange(book.Files);
            book.Authors.Clear();
            book.Tags.Clear();
            book.Files.Clear();
        }

        book.Title = metadata.Title;
        book.AddedAt = metadata.AddedAt;
        book.SortTitle = Domain.Naming.sortTitle(metadata.Title);
        book.Summary = metadata.Summary;
        book.Language = metadata.Language;
        book.Published = metadata.Published;
        book.UpdatedAt = metadata.UpdatedAt;
        book.SeriesIndex = metadata.SeriesIndex;
        book.SourceUrl = metadata.SourceUrl;
        book.SourcePlugin = metadata.SourcePlugin;
        book.SourceId = metadata.SourceId;
        book.Chapters = metadata.Chapters;
        book.DirectoryPath = directoryPath;
        book.CoverPath = metadata.CoverPath is not null && library.Exists(metadata.CoverPath)
            ? metadata.CoverPath
            : null;
        book.Series = metadata.Series is null ? null : await GetOrAddSeriesAsync(metadata.Series, cancellationToken);

        var order = 0;

        foreach (var name in metadata.Authors)
        {
            var author = await GetOrAddAuthorAsync(name, cancellationToken);
            book.Authors.Add(new BookAuthorEntity { Book = book, Author = author, Order = order++ });
        }

        foreach (var name in metadata.Tags.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            var tag = await GetOrAddTagAsync(name, cancellationToken);
            book.Tags.Add(new BookTagEntity { Book = book, Tag = tag });
        }

        foreach (var file in metadata.Files)
        {
            var info = library.FileInfoFor(file.RelativePath);

            if (info is null)
            {
                logger.LogWarning(
                    "{Directory}: {Path} is listed in the sidecar but missing", directoryPath, file.RelativePath);
                continue;
            }

            book.Files.Add(new BookFileEntity
            {
                Book = book,
                Format = file.Format,
                ContentType = string.IsNullOrEmpty(file.ContentType)
                    ? Domain.Formats.contentType(file.Format)
                    : file.ContentType,
                RelativePath = file.RelativePath,
                SizeBytes = info.Length,
                Sha256 = file.Sha256
            });
        }

        if (metadata.Owners is { } owners)
        {
            SyncShelf(book, owners);
        }

        SyncSources(book, metadata.AllSources());
        SyncSupplements(book, SidecarSupplement.Fold(metadata.Supplements ?? []));

        await db.SaveChangesAsync(cancellationToken);
        return new IndexedBook(book, isNew);
    }

    /// <summary>
    /// Makes the index's shelf entries exactly the sidecar's owners. A sidecar with no
    /// <c>Owners</c> at all predates shelves and leaves the index alone; the founder adopts
    /// it (<see cref="ShelfService.AdoptOrphansAsync"/>), which writes the sidecar too.
    /// </summary>
    private void SyncSources(BookEntity book, IReadOnlyList<SidecarSource> wanted)
    {
        // Updated in place rather than replaced, so a source keeps its id across reindexing:
        // the book page and the API address sources by it.
        var byKey = book.Sources.ToDictionary(source => $"{source.Plugin} {source.NormalizedUrl}", StringComparer.Ordinal);
        var keep = new HashSet<string>(StringComparer.Ordinal);

        foreach (var source in wanted)
        {
            var normalized = WorkIdentity.normalizeUrl(source.Url);
            var key = $"{source.Plugin} {normalized}";
            keep.Add(key);

            if (!byKey.TryGetValue(key, out var row))
            {
                row = new BookSourceEntity { Book = book, Plugin = source.Plugin, NormalizedUrl = normalized };
                book.Sources.Add(row);
            }

            row.Url = source.Url;
            row.SourceId = source.SourceId;
            row.AddedAt = source.AddedAt;
            row.LastFetchedAt = source.LastFetchedAt;
        }

        foreach (var (key, row) in byKey)
        {
            if (!keep.Contains(key))
            {
                book.Sources.Remove(row);
                db.BookSources.Remove(row);
            }
        }
    }

    /// <summary>Makes the index's supplement rows exactly the sidecar's, in place like sources.</summary>
    private void SyncSupplements(BookEntity book, IReadOnlyList<SidecarSupplement> wanted)
    {
        var byPlugin = book.Supplements.ToDictionary(row => row.Plugin, StringComparer.Ordinal);

        foreach (var entry in wanted)
        {
            if (!byPlugin.Remove(entry.Plugin, out var row))
            {
                row = new BookSupplementEntity { Book = book, Plugin = entry.Plugin };
                book.Supplements.Add(row);
            }

            row.Mode = entry.Mode;
            row.AppliedAt = entry.AppliedAt;
        }

        foreach (var row in byPlugin.Values)
        {
            book.Supplements.Remove(row);
            db.BookSupplements.Remove(row);
        }
    }

    private void SyncShelf(BookEntity book, IReadOnlyList<SidecarOwner> owners)
    {
        var wanted = owners
            .Where(owner => !string.IsNullOrEmpty(owner.Subject))
            .GroupBy(owner => owner.Subject, StringComparer.Ordinal)
            .ToDictionary(group => group.Key, group => group.Min(owner => owner.AddedAt), StringComparer.Ordinal);

        foreach (var entry in book.Shelf.Where(entry => !wanted.ContainsKey(entry.Owner)).ToList())
        {
            book.Shelf.Remove(entry);
            db.Shelves.Remove(entry);
        }

        foreach (var (subject, addedAt) in wanted)
        {
            if (book.Shelf.All(entry => entry.Owner != subject))
            {
                book.Shelf.Add(new ShelfEntryEntity { Book = book, Owner = subject, AddedAt = addedAt });
            }
        }
    }

    /// <summary>Drops authors, tags, and series that no longer hold a book.</summary>
    public async Task PruneEmptyGroupingsAsync(CancellationToken cancellationToken)
    {
        var authors = await db.Authors.Where(author => author.Books.Count == 0).ToListAsync(cancellationToken);
        var tags = await db.Tags.Where(tag => tag.Books.Count == 0).ToListAsync(cancellationToken);
        var series = await db.Series.Where(entry => entry.Books.Count == 0).ToListAsync(cancellationToken);

        db.Authors.RemoveRange(authors);
        db.Tags.RemoveRange(tags);
        db.Series.RemoveRange(series);

        if (authors.Count + tags.Count + series.Count > 0)
        {
            await db.SaveChangesAsync(cancellationToken);
        }
    }

    private async Task LoadCollectionsAsync(BookEntity book, CancellationToken cancellationToken)
    {
        var entry = db.Entry(book);

        await entry.Collection(candidate => candidate.Authors).LoadAsync(cancellationToken);
        await entry.Collection(candidate => candidate.Tags).LoadAsync(cancellationToken);
        await entry.Collection(candidate => candidate.Files).LoadAsync(cancellationToken);
        await entry.Collection(candidate => candidate.Shelf).LoadAsync(cancellationToken);
        await entry.Collection(candidate => candidate.Sources).LoadAsync(cancellationToken);
        await entry.Collection(candidate => candidate.Supplements).LoadAsync(cancellationToken);
    }

    private async Task<AuthorEntity> GetOrAddAuthorAsync(string name, CancellationToken cancellationToken) =>
        await db.Authors.FirstOrDefaultAsync(author => author.Name == name, cancellationToken)
        ?? AddAndReturn(new AuthorEntity { Name = name, SortName = Domain.Naming.sortAuthor(name) });

    private async Task<TagEntity> GetOrAddTagAsync(string name, CancellationToken cancellationToken) =>
        await db.Tags.FirstOrDefaultAsync(tag => tag.Name == name, cancellationToken)
        ?? AddAndReturn(new TagEntity { Name = name });

    private async Task<SeriesEntity> GetOrAddSeriesAsync(string name, CancellationToken cancellationToken) =>
        await db.Series.FirstOrDefaultAsync(series => series.Name == name, cancellationToken)
        ?? AddAndReturn(new SeriesEntity { Name = name });

    private T AddAndReturn<T>(T entity) where T : class
    {
        db.Add(entity);
        return entity;
    }
}
