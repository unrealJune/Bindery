using System.Text.Json;
using System.Text.Json.Serialization;
using Bindery.Host.Library;

namespace Bindery.Host.Highlights;

/// <summary>
/// The copy of a book's highlights kept beside the book, in <c>bindery.highlights.json</c>.
/// </summary>
/// <remarks>
/// What a person wrote cannot be fetched again from anywhere, so it must not exist only in a
/// database that is documented as safe to delete. This file is to highlights what the
/// <c>bindery.json</c> sidecar is to shelves. It is separate from the sidecar because it is
/// rewritten on every note, and because losing one must not lose the other.
/// </remarks>
public sealed class HighlightStore(LibraryStore library, ILogger<HighlightStore> logger)
{
    public const string FileName = "bindery.highlights.json";

    private static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    /// <summary>What the file holds; empty when there is none. Null when it is there but unreadable.</summary>
    public async Task<IReadOnlyList<StoredHighlight>?> ReadAsync(string directory, CancellationToken cancellationToken)
    {
        var path = library.Resolve($"{directory}/{FileName}");

        if (!File.Exists(path))
        {
            return [];
        }

        try
        {
            await using var stream = File.OpenRead(path);
            var file = await JsonSerializer.DeserializeAsync<HighlightFile>(stream, Json, cancellationToken);
            return file?.Highlights ?? [];
        }
        catch (Exception ex) when (ex is JsonException or IOException or UnauthorizedAccessException)
        {
            logger.LogWarning(ex, "unreadable highlights at {Path}", path);
            return null;
        }
    }

    /// <summary>Replaces the file in one step, so a crash leaves the old one or the new one.</summary>
    public async Task WriteAsync(string directory, IReadOnlyList<StoredHighlight> highlights, CancellationToken cancellationToken)
    {
        // The book's directory is gone, or was never there: do not bring back an empty shell.
        if (!library.Exists($"{directory}/{LibraryStore.SidecarName}"))
        {
            return;
        }

        var path = library.Resolve($"{directory}/{FileName}");

        if (highlights.Count == 0)
        {
            File.Delete(path);
            return;
        }

        var partial = path + ".partial";

        await using (var stream = File.Create(partial))
        {
            await JsonSerializer.SerializeAsync(stream, new HighlightFile(1, highlights), Json, cancellationToken);
        }

        File.Move(partial, path, overwrite: true);
    }
}

/// <summary>A stored format: adding members is fine, renaming or repurposing them is not.</summary>
public sealed record HighlightFile(int Version, IReadOnlyList<StoredHighlight> Highlights);

/// <summary>One entry in the file. <c>Deleted</c> entries are kept so a rescan does not undo a deletion.</summary>
public sealed record StoredHighlight(
    Guid Id,
    string Owner,
    string Text,
    string? Note,
    string Color,
    string? Before,
    string? After,
    string? Chapter,
    string? Href,
    int SpineIndex,
    double Progression,
    double TotalProgression,
    DateTimeOffset CreatedAt,
    DateTimeOffset ModifiedAt,
    bool Deleted);
