using System.Security.Cryptography;
using System.Text;
using Bindery.Core;
using Bindery.Host.Data;
using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Catalog;

/// <summary>
/// The shelf as a syncing client sees it (docs/CLIENT-API.md §3): the same books
/// <see cref="CatalogService"/> reads, plus the revisions that let a device ask "has
/// anything changed?" without downloading the answer.
/// </summary>
public sealed class ClientShelf(BinderyDbContext db, CatalogService catalog)
{
    /// <summary>
    /// A fingerprint of everything on <paramref name="owner"/>'s shelf. Built from a narrow
    /// projection rather than the full records, because this is the request a phone makes
    /// every few hours and usually the only one.
    /// </summary>
    public async Task<(string Revision, int Count)> RevisionAsync(string owner, CancellationToken cancellationToken)
    {
        var rows = await db.Books
            .AsNoTracking()
            .Where(book => book.Shelf.Any(entry => entry.Owner == owner))
            .OrderBy(book => book.Id)
            .Select(book => new
            {
                book.Id,
                book.Title,
                book.UpdatedAt,
                book.Chapters,
                book.CoverPath,
                book.SeriesId,
                book.SeriesIndex,
                SummaryLength = book.Summary == null ? 0 : book.Summary.Length,
                Files = book.Files.OrderBy(file => file.Format).Select(file => file.Sha256).ToList()
            })
            .ToListAsync(cancellationToken);

        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);

        foreach (var row in rows)
        {
            Feed(hash, row.Id.ToString("N"), row.Title, row.UpdatedAt.UtcTicks.ToString(), row.Chapters?.ToString(),
                row.CoverPath, row.SeriesId?.ToString(), row.SeriesIndex?.ToString("R"), row.SummaryLength.ToString());
            Feed(hash, [.. row.Files]);
        }

        return (Short(hash.GetHashAndReset()), rows.Count);
    }

    /// <summary>One page of the shelf in its stable order: sort title, then id.</summary>
    public Task<Page<Domain.Book>> PageAsync(string owner, int page, int size, CancellationToken cancellationToken) =>
        catalog.AllStableAsync(owner, page, size, cancellationToken);

    /// <summary>A fingerprint of one book: changes when anything a client stores about it does.</summary>
    public static string RevisionOf(Domain.Book book)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);

        Feed(hash, book.Title, book.SortTitle, book.Summary.OrNull(), book.Language.OrNull(),
            book.Series.OrNull()?.Name, book.Series.OrNull()?.Index.OrNullable()?.ToString("R"),
            book.Published.OrNullable()?.UtcTicks.ToString(), book.Updated.UtcTicks.ToString(),
            book.SourceUrl.OrNull(), book.SourcePlugin.OrNull(), book.Chapters.OrNullable()?.ToString(),
            book.HasCover ? "cover" : null);
        Feed(hash, [.. book.Authors.AsList().Select(author => author.Name)]);
        Feed(hash, [.. book.Tags.AsList()]);
        Feed(hash, [.. book.Files.AsList().OrderBy(file => file.Format).Select(file => $"{file.Format}:{file.Sha256}:{file.SizeBytes}")]);

        return Short(hash.GetHashAndReset());
    }

    /// <summary>Length-prefixed, so ("ab","c") and ("a","bc") never hash alike.</summary>
    private static void Feed(IncrementalHash hash, params string?[] values)
    {
        hash.AppendData(BitConverter.GetBytes(values.Length));

        foreach (var value in values)
        {
            var bytes = Encoding.UTF8.GetBytes(value ?? "\0");
            hash.AppendData(BitConverter.GetBytes(bytes.Length));
            hash.AppendData(bytes);
        }
    }

    private static string Short(byte[] digest) => Convert.ToHexString(digest, 0, 8).ToLowerInvariant();
}
