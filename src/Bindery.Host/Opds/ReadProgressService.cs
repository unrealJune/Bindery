using System.Security.Claims;
using System.Security.Cryptography;
using System.Text;
using Bindery.Host.Data;
using Bindery.Host.Security;
using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Opds;

/// <summary>
/// Reading positions, per (book, feed token). A push from a reader overwrites whatever
/// that same token last pushed; tokens never see each other's positions.
/// </summary>
/// <remarks>
/// There is deliberately no history: the newest position wins, matching what every
/// ereader sync service does and keeping the table the size of the library, not the
/// size of the library times its reading history.
/// </remarks>
public sealed class ReadProgressService(BinderyDbContext db)
{
    /// <summary>
    /// The position for (book, token), if the book is on <paramref name="owner"/>'s shelf.
    /// A book that has left the shelf keeps its row but stops answering for it.
    /// </summary>
    public async Task<ReadProgressEntity?> GetAsync(
        string owner,
        Guid bookId,
        Guid tokenId,
        CancellationToken cancellationToken)
    {
        return await db.ReadProgress
            .AsNoTracking()
            .Where(p => p.Book!.Shelf.Any(entry => entry.Owner == owner))
            .SingleOrDefaultAsync(p => p.BookId == bookId && p.TokenId == tokenId, cancellationToken);
    }

    /// <summary>
    /// Upserts the position for (book, token). Returns null when the book is not on
    /// <paramref name="owner"/>'s shelf — whether or not it exists, so the caller answers
    /// 404 either way and never writes a row for a book the reader cannot see.
    /// </summary>
    public async Task<ReadProgressEntity?> UpsertAsync(
        string owner,
        Guid bookId,
        Guid tokenId,
        string progress,
        double? percentage,
        string? device,
        string? deviceId,
        CancellationToken cancellationToken)
    {
        var bookExists = await db.Shelves.AnyAsync(
            entry => entry.BookId == bookId && entry.Owner == owner, cancellationToken);

        if (!bookExists)
        {
            return null;
        }

        var row = await db.ReadProgress
            .SingleOrDefaultAsync(p => p.BookId == bookId && p.TokenId == tokenId, cancellationToken);

        if (row is null)
        {
            row = new ReadProgressEntity
            {
                BookId = bookId,
                TokenId = tokenId,
            };
            db.ReadProgress.Add(row);
        }

        row.Progress = progress;
        row.Percentage = percentage;
        row.Device = device;
        row.DeviceId = deviceId;
        row.UpdatedAt = DateTimeOffset.UtcNow;

        await db.SaveChangesAsync(cancellationToken);
        return row;
    }

    // ------------------------------------------------------------ across a person's devices
    // The client API (docs/CLIENT-API.md §4): each device still writes only its own row,
    // but a read answers with the newest row among every device the person has.

    /// <summary>
    /// The token that authenticated the request. A browser session has no token row, so it
    /// gets a stable stand-in derived from the person — one per person, never one shared
    /// by everyone signed in, which would let two people read each other's place.
    /// </summary>
    public static Guid TokenIdOf(ClaimsPrincipal user) =>
        Guid.TryParse(user.FindFirstValue(BinderyClaims.TokenId), out var tokenId)
            ? tokenId
            : SessionTokenId(Identity.SubjectOf(user));

    public static Guid SessionTokenId(string subject)
    {
        var digest = SHA256.HashData(Encoding.UTF8.GetBytes("bindery:session-progress:" + subject));
        return new Guid(digest.AsSpan(0, 16));
    }

    /// <summary>A position together with the name of the device token that wrote it.</summary>
    public sealed record DevicePosition(ReadProgressEntity Row, string? TokenName);

    /// <summary>The newest position for each book on <paramref name="owner"/>'s shelf that has one.</summary>
    public async Task<IReadOnlyList<DevicePosition>> LatestAsync(string owner, CancellationToken cancellationToken) =>
        Newest(await OwnRowsAsync(owner, bookId: null, cancellationToken));

    /// <summary>The newest position for one book among <paramref name="owner"/>'s devices, or null.</summary>
    public async Task<DevicePosition?> LatestAsync(string owner, Guid bookId, CancellationToken cancellationToken) =>
        Newest(await OwnRowsAsync(owner, bookId, cancellationToken)).FirstOrDefault();

    /// <summary>
    /// Stores (book, token) as of <paramref name="readAt"/> — when the reading happened, which
    /// for a device that was offline is not now. A device's row only moves forward, so a
    /// retried or reordered push is accepted and changes nothing. Returns false when the
    /// book is not on <paramref name="owner"/>'s shelf.
    /// </summary>
    public async Task<bool> RecordAsync(
        string owner,
        Guid bookId,
        Guid tokenId,
        string progress,
        double? percentage,
        string? device,
        DateTimeOffset readAt,
        CancellationToken cancellationToken)
    {
        if (!await db.Shelves.AnyAsync(entry => entry.BookId == bookId && entry.Owner == owner, cancellationToken))
        {
            return false;
        }

        var now = DateTimeOffset.UtcNow;
        readAt = readAt > now ? now : readAt.ToUniversalTime();

        var row = await db.ReadProgress
            .SingleOrDefaultAsync(p => p.BookId == bookId && p.TokenId == tokenId, cancellationToken);

        if (row is null)
        {
            row = new ReadProgressEntity { BookId = bookId, TokenId = tokenId };
            db.ReadProgress.Add(row);
        }
        else if (row.UpdatedAt > readAt)
        {
            return true;
        }

        row.Progress = progress;
        row.Percentage = percentage;
        row.Device = device;
        row.DeviceId = tokenId.ToString();
        row.UpdatedAt = readAt;

        await db.SaveChangesAsync(cancellationToken);
        return true;
    }

    private async Task<List<DevicePosition>> OwnRowsAsync(string owner, Guid? bookId, CancellationToken cancellationToken)
    {
        // Revoked tokens count: the reading a lost phone reported still happened.
        var tokens = await db.FeedTokens
            .AsNoTracking()
            .Where(token => token.Subject == owner)
            .ToDictionaryAsync(token => token.Id, token => token.Name, cancellationToken);

        var ids = tokens.Keys.Append(SessionTokenId(owner)).ToList();

        var rows = await db.ReadProgress
            .AsNoTracking()
            .Where(p => ids.Contains(p.TokenId) && p.Book!.Shelf.Any(entry => entry.Owner == owner))
            .Where(p => bookId == null || p.BookId == bookId)
            .ToListAsync(cancellationToken);

        return [.. rows.Select(row => new DevicePosition(row, tokens.GetValueOrDefault(row.TokenId)))];
    }

    private static IReadOnlyList<DevicePosition> Newest(IEnumerable<DevicePosition> rows) =>
        [.. rows.GroupBy(position => position.Row.BookId)
            .Select(group => group.MaxBy(position => position.Row.UpdatedAt)!)];
}
