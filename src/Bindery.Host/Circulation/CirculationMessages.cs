using System.Globalization;
using System.Text;
using Bindery.Core;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using CirculationCore = Bindery.Core.Circulation;

namespace Bindery.Host.Circulation;

public sealed record ComposedMessage(string Subject, string Body);

/// <summary>
/// Turns a lifecycle event into words a person can act on.
/// </summary>
/// <remarks>
/// Plain text only. Every value here originated at a library, passed through a plugin, and
/// is going into an email client — none of it is ever treated as markup.
/// </remarks>
public static class CirculationMessages
{
    public const string SecretsUnreadable =
        "Bindery can no longer read this card's saved details — its encryption keys have changed. " +
        "Enter the card number and PIN again to resume syncing.";

    /// <summary>
    /// What the card's owner reads after a failed sync. The plugin's own words are kept: they
    /// are the only record of what the library actually did, and replacing them with a
    /// generic line is how an outage came to read as a wrong PIN.
    /// </summary>
    public static string SyncProblem(
        CirculationCore.SyncFailure failure,
        CirculationCore.SyncDecision decision,
        string detail,
        CirculationOptions options)
    {
        if (failure.IsCredentialsUnavailable)
        {
            return SecretsUnreadable;
        }

        if (failure.IsCredentialsRefused)
        {
            return decision.Parked || decision.Health.NeedsAttention
                ? $"The library refused this card's PIN {Times(decision.Health.Refusals)} in a row, so Bindery has stopped " +
                  "checking the card to keep it from being locked. Re-enter the PIN — or, if it is right, check it again."
                : $"The library didn't accept this card's PIN. Library sites sometimes do that during an outage, so Bindery " +
                  $"will try once more in about {Hours(options.CredentialRetryDelay)} before asking you to re-enter it.";
        }

        var what = Sentence(detail);
        return failure.IsThrottled
            ? $"The library asked Bindery to slow down ({what.TrimEnd('.')}). It will try again later."
            : $"Couldn't check this card: {what}";
    }

    /// <summary>The mail sent once, when a card stops syncing until its owner acts.</summary>
    public static ComposedMessage ComposeAttention(CirculationAccountEntity account, BinderyOptions options)
    {
        var body = new StringBuilder();
        body.AppendLine($"Bindery has stopped checking your {account.LibraryName} card{For(account)}.");
        body.AppendLine();
        body.AppendLine(account.LastError ?? "The library did not accept the card's PIN.");
        body.AppendLine();
        body.AppendLine("Until then, holds becoming ready and due dates on this card will not be noticed.");
        AppendLinks(body, options, "Library cards", "/library-cards");

        return new ComposedMessage($"Library card needs attention: {account.LibraryName}", body.ToString());
    }

    /// <summary>The mail sent once, when a card has been failing to sync for a long time.</summary>
    public static ComposedMessage ComposeStalled(CirculationAccountEntity account, BinderyOptions options)
    {
        var since = account.FailingSince ?? account.LastAttemptAt ?? DateTimeOffset.UtcNow;
        var body = new StringBuilder();
        body.AppendLine($"Bindery hasn't been able to check your {account.LibraryName} card{For(account)} since " +
                        $"{since.UtcDateTime.ToString("dddd d MMMM, HH:mm 'UTC'", CultureInfo.InvariantCulture)}.");
        body.AppendLine();
        body.AppendLine($"The most recent problem: {account.LastError ?? "the library did not answer."}");
        body.AppendLine();
        body.AppendLine("It keeps trying on its own and there is nothing you need to do — but until it gets through, " +
                        "a hold becoming ready or a loan coming due on this card may not be noticed. " +
                        "The library's own site or app has the current picture.");
        AppendLinks(body, options, "Library cards", "/library-cards");

        return new ComposedMessage($"Can't check your library card: {account.LibraryName}", body.ToString());
    }

    /// <summary>A plugin's message fragment ("the library returned HTTP 503") as a sentence.</summary>
    public static string Sentence(string? fragment)
    {
        var text = NotificationText(fragment);

        if (text.Length == 0)
        {
            return "No reason was given.";
        }

        text = char.ToUpperInvariant(text[0]) + text[1..];
        return text.EndsWith('.') || text.EndsWith('!') || text.EndsWith('?') ? text : text + ".";
    }

    private static string NotificationText(string? value) =>
        string.Join(' ', (value ?? string.Empty).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)).Trim();

    private static string Times(int count) => count switch
    {
        <= 1 => "once",
        2 => "twice",
        _ => $"{count} times"
    };

    private static string Hours(TimeSpan delay) =>
        delay.TotalHours >= 1.5 ? $"{Math.Round(delay.TotalHours)} hours"
        : delay.TotalMinutes >= 50 ? "an hour"
        : $"{Math.Max(1, Math.Round(delay.TotalMinutes))} minutes";

    private static string For(CirculationAccountEntity account) =>
        string.IsNullOrWhiteSpace(account.DisplayName) ? string.Empty : $" ({account.DisplayName})";

    private static void AppendLinks(StringBuilder body, BinderyOptions options, string label, string path)
    {
        var root = options.Notifications.Email.LinkBaseUrl ?? options.PublicBaseUrl;

        if (!string.IsNullOrWhiteSpace(root))
        {
            body.AppendLine();
            body.AppendLine($"{label}: {root.TrimEnd('/')}{path}");
        }

        body.AppendLine();
        body.AppendLine("— Bindery. Change what you are told about on the Library cards page.");
    }

    public static ComposedMessage Compose(
        CirculationAccountEntity account,
        CirculationItemEntity item,
        CirculationCore.Event @event,
        BinderyOptions options)
    {
        var digital = item.Medium == Protocol.Medium.Digital.Wire;
        var title = item.Title;

        var subject = @event switch
        {
            CirculationCore.Event.BecameReady => digital ? $"Ready to borrow: {title}" : $"Ready for pickup: {title}",
            CirculationCore.Event.PickupReminder => digital ? $"Borrow soon: {title}" : $"Pick up soon: {title}",
            _ when @event.IsWentInTransit => $"On its way: {title}",
            _ when @event.IsHoldExpired => $"Hold expired: {title}",
            _ when @event.IsHoldClosed => $"Hold removed: {title}",
            CirculationCore.Event.DueReminder => $"Due soon: {title}",
            _ when @event.IsBecameOverdue => $"Overdue: {title}",
            _ => title
        };

        var medium = digital ? Protocol.Medium.Digital : Protocol.Medium.Physical;
        var body = new StringBuilder();

        body.AppendLine(title);

        if (!string.IsNullOrWhiteSpace(item.Authors))
        {
            body.AppendLine(item.Authors);
        }

        body.AppendLine(digital ? "Digital — borrowed through the library's lending app" : "Physical copy");
        body.AppendLine();
        body.AppendLine(CirculationCore.describe(medium, @event));

        if (!digital && !string.IsNullOrWhiteSpace(item.PickupLocation) && @event is CirculationCore.Event.PickupReminder)
        {
            body.AppendLine($"Pickup branch: {item.PickupLocation}");
        }

        if (item.DueAt is { } due && (@event.IsBecameOverdue || @event is CirculationCore.Event.DueReminder))
        {
            body.AppendLine($"Due: {due.UtcDateTime.ToString("dddd d MMMM yyyy", CultureInfo.InvariantCulture)}");
        }

        body.AppendLine();
        body.Append("Library: ").Append(account.LibraryName);

        if (!string.IsNullOrWhiteSpace(account.DisplayName))
        {
            body.Append(" (").Append(account.DisplayName).Append(')');
        }

        body.AppendLine();

        if (item.Url is not null)
        {
            body.AppendLine($"Catalog record: {item.Url}");
        }

        var root = options.Notifications.Email.LinkBaseUrl ?? options.PublicBaseUrl;

        if (!string.IsNullOrWhiteSpace(root))
        {
            body.AppendLine($"All your holds: {root.TrimEnd('/')}/holds");
        }

        body.AppendLine();
        body.AppendLine("— Bindery. Change what you are told about on the Library cards page.");

        return new ComposedMessage(subject, body.ToString());
    }
}
