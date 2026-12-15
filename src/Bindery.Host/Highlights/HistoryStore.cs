using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Bindery.Host.Library;

namespace Bindery.Host.Highlights;

/// <summary>
/// What people wrote that is no longer in any book: <c>bindery.history.jsonl</c>, at the root
/// of the library.
/// </summary>
/// <remarks>
/// <para>
/// A book's own highlights file goes when the book's directory does, and holds only the
/// latest version of each highlight. This one is outside every book and gains a line whenever
/// something would otherwise be lost: an edit that replaced words, a deletion, the losing
/// side of a conflict, or a whole book going. Lines leave it only when what they hold is back
/// in a book, or when their owner erases them.
/// </para>
/// <para>
/// One JSON object a line, so adding one never rewrites the others, and a line cut short by a
/// crash costs that line alone. Callers hold <see cref="HighlightService"/>'s gate.
/// </para>
/// </remarks>
public sealed class HistoryStore(LibraryStore library, ILogger<HistoryStore> logger)
{
    public const string FileName = "bindery.history.jsonl";

    private static readonly JsonSerializerOptions Json = new() { DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };

    // A rescan asks once per book. The stamp is the file's own, so a change made by hand counts.
    private (DateTime Written, long Length, IReadOnlyList<HistoryEntry> Entries)? _read;

    private string Path => library.Resolve(FileName);

    public async Task<IReadOnlyList<HistoryEntry>> ReadAsync(CancellationToken cancellationToken)
    {
        var file = new FileInfo(Path);

        if (!file.Exists)
        {
            return [];
        }

        if (_read is { } read && read.Written == file.LastWriteTimeUtc && read.Length == file.Length)
        {
            return read.Entries;
        }

        var entries = new List<HistoryEntry>();

        foreach (var line in await File.ReadAllLinesAsync(Path, cancellationToken))
        {
            if (Parse(line) is { } entry)
            {
                entries.Add(entry);
            }
        }

        _read = (file.LastWriteTimeUtc, file.Length, entries);
        return entries;
    }

    /// <summary>Adds entries, on disk before this returns.</summary>
    public async Task AppendAsync(IReadOnlyList<HistoryEntry> entries, CancellationToken cancellationToken)
    {
        if (entries.Count == 0)
        {
            return;
        }

        // Starts on a line of its own, whatever a crash left at the end of the last one.
        var text = new StringBuilder("\n");

        foreach (var entry in entries)
        {
            text.Append(JsonSerializer.Serialize(entry, Json)).Append('\n');
        }

        _read = null;
        await using var stream = new FileStream(Path, FileMode.Append, FileAccess.Write, FileShare.Read);
        await stream.WriteAsync(Encoding.UTF8.GetBytes(text.ToString()), cancellationToken);
        stream.Flush(flushToDisk: true);
    }

    /// <summary>
    /// Replaces entries, or drops those <paramref name="change"/> answers null for. Lines that
    /// cannot be read are kept as they are.
    /// </summary>
    public async Task RewriteAsync(Func<HistoryEntry, HistoryEntry?> change, CancellationToken cancellationToken)
    {
        if (!File.Exists(Path))
        {
            return;
        }

        var lines = new List<string>();
        var changed = false;

        foreach (var line in await File.ReadAllLinesAsync(Path, cancellationToken))
        {
            if (string.IsNullOrWhiteSpace(line))
            {
                continue;
            }

            if (Parse(line) is not { } entry)
            {
                lines.Add(line);
                continue;
            }

            var next = change(entry);
            changed |= !ReferenceEquals(next, entry);

            if (next is not null)
            {
                lines.Add(ReferenceEquals(next, entry) ? line : JsonSerializer.Serialize(next, Json));
            }
        }

        if (!changed)
        {
            return;
        }

        _read = null;
        var partial = Path + ".partial";

        await using (var stream = File.Create(partial))
        {
            await stream.WriteAsync(Encoding.UTF8.GetBytes(string.Concat(lines.Select(line => line + "\n"))), cancellationToken);
            // On disk before it replaces the only other copy.
            stream.Flush(flushToDisk: true);
        }

        File.Move(partial, Path, overwrite: true);
    }

    private HistoryEntry? Parse(string line)
    {
        if (string.IsNullOrWhiteSpace(line))
        {
            return null;
        }

        try
        {
            return JsonSerializer.Deserialize<HistoryEntry>(line, Json);
        }
        catch (JsonException ex)
        {
            // Never the line itself: it is what someone wrote.
            logger.LogWarning("an unreadable line in {File} was left alone ({Problem})", FileName, ex.GetType().Name);
            return null;
        }
    }
}

[JsonConverter(typeof(JsonStringEnumConverter<KeptBecause>))]
public enum KeptBecause
{
    /// <summary>The words an edit replaced.</summary>
    Edited,

    Deleted,

    /// <summary>A change that arrived after a newer one had been made elsewhere.</summary>
    Superseded,

    /// <summary>The book left the library, with everything in it.</summary>
    BookRemoved,

    /// <summary>The book was folded into <see cref="HistoryEntry.MergedInto"/>. Holds no highlights.</summary>
    BookMerged
}

/// <summary>A stored format: adding members is fine, renaming or repurposing them is not.</summary>
public sealed record HistoryEntry(
    Guid Id,
    DateTimeOffset At,
    KeptBecause Because,
    KeptBook Book,
    IReadOnlyList<StoredHighlight> Highlights,
    IReadOnlyList<KeptPosition>? Positions = null,
    Guid? MergedInto = null);

/// <summary>Enough about a book to know it again when it comes back.</summary>
public sealed record KeptBook(
    Guid Id,
    string Title,
    IReadOnlyList<string> Authors,
    IReadOnlyList<string> SourceUrls,
    IReadOnlyList<string> SourceIds,
    IReadOnlyList<string> Files);

/// <summary>A device's place in a book that has gone. The token is named by id, never by value.</summary>
public sealed record KeptPosition(
    Guid TokenId,
    string Progress,
    double? Percentage,
    string? Device,
    string? DeviceId,
    DateTimeOffset UpdatedAt);
