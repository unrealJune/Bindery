using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Library;

public sealed record ScanReport(int Added, int Updated, int Removed, int Skipped, IReadOnlyList<string> Problems)
{
    public int Total => Added + Updated;
}

/// <summary>
/// Rebuilds the index from the files on disk.
/// </summary>
/// <remarks>
/// This is what makes "the database is a rebuildable index" a fact rather than a slogan.
/// Delete <c>bindery.db</c>, restart, run a scan, and the library is back — because every
/// book directory carries a <c>bindery.json</c> sidecar with the metadata the database
/// would otherwise be the only copy of — shelves included,
/// and people's highlights from the file beside it.
/// </remarks>
public sealed class LibraryScanner(
    BinderyDbContext db,
    LibraryStore library,
    BookIndexer indexer,
    ShelfService shelves,
    HighlightService highlights,
    ILogger<LibraryScanner> logger)
{
    public async Task<ScanReport> ScanAsync(CancellationToken cancellationToken)
    {
        var added = 0;
        var updated = 0;
        var skipped = 0;
        var problems = new List<string>();

        var onDisk = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (var directory in library.EnumerateBookDirectories())
        {
            cancellationToken.ThrowIfCancellationRequested();
            onDisk.Add(directory);

            // Read and index under the shelf gate, so a shelf change cannot land between the
            // sidecar being read and the index being made to match it.
            using var hold = await ShelfService.HoldAsync(cancellationToken);

            var sidecar = await library.ReadSidecarAsync(directory, cancellationToken);

            if (sidecar is null)
            {
                problems.Add($"{directory}: unreadable {LibraryStore.SidecarName}");
                skipped++;
                continue;
            }

            try
            {
                var existing = await indexer.FindForAsync(sidecar.Id, directory, cancellationToken);
                var indexed = await indexer.IndexAsync(sidecar, directory, existing, cancellationToken);
                await highlights.RestoreAsync(indexed.Book.Id, directory, cancellationToken);

                if (indexed.WasNew)
                {
                    added++;
                }
                else
                {
                    updated++;
                }
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                logger.LogError(ex, "could not index {Directory}", directory);
                problems.Add($"{directory}: {ex.Message}");
                skipped++;
            }
        }

        // Rows whose directory is gone. The files are the source of truth, so the row goes
        // — never the other way round.
        var orphans = await db.Books
            .Where(book => !string.IsNullOrEmpty(book.DirectoryPath))
            .Select(book => new { book.Id, book.DirectoryPath })
            .ToListAsync(cancellationToken);

        var removedIds = orphans
            .Where(candidate => !onDisk.Contains(candidate.DirectoryPath))
            .Select(candidate => candidate.Id)
            .ToList();

        if (onDisk.Count == 0 && removedIds.Count > 0)
        {
            // A volume that is not mounted looks exactly like a library someone emptied, and
            // only one of those can be put right afterwards.
            logger.LogError("the library folder holds no books but the index has {Count}; nothing was removed", removedIds.Count);
            problems.Add(
                $"The library folder has no books in it, but Bindery knows of {removedIds.Count}. " +
                "Nothing was removed. Check that its storage is mounted, then rescan.");
            removedIds.Clear();
        }

        var removed = 0;

        foreach (var id in removedIds)
        {
            using var hold = await ShelfService.HoldAsync(cancellationToken);

            try
            {
                await highlights.KeepBookAsync(id, cancellationToken);
                await db.Books.Where(book => book.Id == id).ExecuteDeleteAsync(cancellationToken);
                removed++;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                logger.LogError(ex, "could not keep what was written in {Book}, so it was not removed", id);
                problems.Add($"{id}: what was written in it could not be saved, so it was not removed.");
            }
        }

        db.ChangeTracker.Clear();

        await indexer.PruneEmptyGroupingsAsync(cancellationToken);

        // Books copied in by hand, and sidecars from before shelves, belong to nobody yet.
        await shelves.AdoptOrphansAsync(cancellationToken);

        var report = new ScanReport(added, updated, removed, skipped, problems);

        logger.LogInformation(
            "library scan complete: {Added} added, {Updated} updated, {Removed} removed, {Skipped} skipped",
            report.Added, report.Updated, report.Removed, report.Skipped);

        return report;
    }
}
