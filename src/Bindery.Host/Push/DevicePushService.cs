using Bindery.Host.Data;
using Bindery.Host.Notifications;
using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Push;

/// <summary>
/// Where to reach each paired device, and telling them a book has new content
/// (docs/CLIENT-API.md §3.7).
/// </summary>
/// <remarks>
/// This is not the notification outbox. That carries messages to a person, who chooses the
/// categories they want; this tells a device that the shelf it mirrors has moved, and the
/// device's own switch — it registers or it does not — is the preference. What the two share
/// is the rule that matters: nothing a plugin says is sent. The host sees a book filed with
/// different files and writes the text itself, from the book's title.
///
/// Registrations are not library data and are not in any sidecar. A rebuilt index starts
/// without them, and devices put them back the next time they launch.
/// </remarks>
public sealed class DevicePushService(BinderyDbContext db, ApnsClient apns, ILogger<DevicePushService> logger)
{
    public const string Apns = "apns";

    /// <summary>The push services this server can send through.</summary>
    public IReadOnlyList<string> Providers => apns.IsConfigured ? [Apns] : [];

    /// <summary>Why a registration cannot be taken, or null when it can.</summary>
    public string? Problem(string? provider, string? token, string? environment)
    {
        if (provider is null || !Providers.Contains(provider, StringComparer.Ordinal))
        {
            return "This server does not send through that push service.";
        }

        if (environment is not (null or ApnsClient.Production or ApnsClient.Development))
        {
            return "environment must be production or development.";
        }

        // It becomes part of a URL sent to Apple, so it is hexadecimal or it is refused.
        return token is { Length: >= 32 and <= 200 } && token.Length % 2 == 0 && token.All(Uri.IsHexDigit)
            ? null
            : "That is not a device token.";
    }

    public async Task RegisterAsync(
        string owner, Guid tokenId, string provider, string token, string? environment, CancellationToken cancellationToken)
    {
        var row = await db.DevicePushes.FirstOrDefaultAsync(push => push.TokenId == tokenId, cancellationToken);

        if (row is null)
        {
            row = new DevicePushEntity { TokenId = tokenId };
            db.DevicePushes.Add(row);
        }

        row.Owner = owner;
        row.Provider = provider;
        row.Token = token.ToLowerInvariant();
        row.Environment = environment ?? ApnsClient.Production;
        row.UpdatedAt = DateTimeOffset.UtcNow;

        // One phone, one registration: a device paired again under a new token, or handed
        // to someone else, must not go on being told about the old shelf.
        var stale = await db.DevicePushes
            .Where(push => push.Token == row.Token && push.Provider == provider && push.TokenId != tokenId)
            .ToListAsync(cancellationToken);
        db.DevicePushes.RemoveRange(stale);

        await db.SaveChangesAsync(cancellationToken);
    }

    public async Task UnregisterAsync(string owner, Guid tokenId, CancellationToken cancellationToken)
    {
        var rows = await db.DevicePushes
            .Where(push => push.TokenId == tokenId && push.Owner == owner)
            .ToListAsync(cancellationToken);

        db.DevicePushes.RemoveRange(rows);
        await db.SaveChangesAsync(cancellationToken);
    }

    /// <summary>
    /// Tells every device of everyone holding the book that it has new content. Never
    /// throws: a push must not be able to fail the download it is about.
    /// </summary>
    public async Task BookUpdatedAsync(Guid bookId, string title, CancellationToken cancellationToken)
    {
        if (!apns.IsConfigured)
        {
            return;
        }

        try
        {
            var revoked = db.FeedTokens.Where(token => token.RevokedAt != null).Select(token => token.Id);

            var devices = await db.DevicePushes
                .Where(push => push.Provider == Apns
                               && db.Shelves.Any(entry => entry.BookId == bookId && entry.Owner == push.Owner)
                               && !revoked.Contains(push.TokenId))
                .ToListAsync(cancellationToken);

            if (devices.Count == 0)
            {
                return;
            }

            // Titles come from library data; a notification is one line of it.
            var alert = new ApnsAlert(
                "New chapters", NotificationService.SingleLine(title), $"book-{bookId:N}", "new-chapters", bookId);

            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeout.CancelAfter(TimeSpan.FromSeconds(20));

            var outcomes = await Task.WhenAll(devices.Select(device =>
                apns.SendAsync(device.Token, device.Environment, alert, timeout.Token)));

            var gone = devices.Where((_, index) => outcomes[index] == ApnsOutcome.Gone).ToList();

            if (gone.Count > 0)
            {
                db.DevicePushes.RemoveRange(gone);
                await db.SaveChangesAsync(cancellationToken);
            }

            logger.LogInformation(
                "pushed new chapters to {Sent} of {Devices} device(s); {Gone} no longer registered with Apple",
                outcomes.Count(outcome => outcome == ApnsOutcome.Sent), devices.Count, gone.Count);
        }
        catch (Exception ex)
        {
            logger.LogWarning(ex, "could not push news of book {Book}", bookId);
        }
    }
}
