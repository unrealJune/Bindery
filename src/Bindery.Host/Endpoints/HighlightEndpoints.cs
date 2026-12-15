using System.Security.Claims;
using System.Text.Json.Serialization;
using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;

namespace Bindery.Host.Endpoints;

/// <summary>Highlights and notes in the client API (docs/CLIENT-API.md §5).</summary>
public static class HighlightEndpoints
{
    public static void MapHighlights(this IEndpointRouteBuilder api)
    {
        api.MapGet("/highlights", async (ClaimsPrincipal user, HighlightService highlights, string? since, int? size, CancellationToken ct) =>
        {
            var page = await highlights.ChangesAsync(
                Identity.SubjectOf(user),
                long.TryParse(since, out var cursor) ? cursor : null,
                Math.Clamp(size ?? 200, 1, 500),
                ct);

            return Results.Ok(new HighlightPageView(
                [.. page.Items.Select(HighlightView.From)], page.Cursor.ToString(), page.More));
        });

        api.MapPost("/highlights", async (
            [FromBody] HighlightBatch? body, ClaimsPrincipal user, HighlightService highlights, CancellationToken ct) =>
        {
            if (body?.Items is not { } items || items.Any(item => item is null))
            {
                return Results.BadRequest(new ErrorView("invalid_request", "Send a list of highlights as items."));
            }

            if (items.Count > HighlightService.MaxBatch)
            {
                return Results.BadRequest(new ErrorView("too_many", $"Send at most {HighlightService.MaxBatch} highlights at a time."));
            }

            var outcomes = await highlights.ApplyAsync(Identity.SubjectOf(user), [.. items.Select(item => item!.ToChange())], ct);
            return Results.Ok(new { results = outcomes.Select(HighlightResultView.From) });
        });
    }
}

public sealed record HighlightBatch(IReadOnlyList<HighlightWrite?>? Items);

public sealed record HighlightWrite(
    Guid Id,
    Guid? BookId,
    string? Text,
    string? Note,
    string? Color,
    string? Before,
    string? After,
    string? Chapter,
    LocatorView? Locator,
    DateTimeOffset? CreatedAt,
    DateTimeOffset? ModifiedAt,
    bool Deleted = false)
{
    // A missing locator becomes one that is out of range, so there is one refusal for both.
    public HighlightChange ToChange() => new(
        Id, BookId, Text, Note, Color, Before, After, Chapter,
        Locator?.Href, Locator?.SpineIndex ?? -1, Locator?.Progression ?? 0, Locator?.TotalProgression ?? 0,
        CreatedAt, ModifiedAt, Deleted);
}

public sealed record HighlightPageView(IReadOnlyList<HighlightView> Items, string Cursor, bool More);

public sealed record HighlightView(
    Guid Id,
    Guid BookId,
    string Text,
    string? Note,
    string Color,
    string? Before,
    string? After,
    LocatorView Locator,
    string? Chapter,
    DateTimeOffset CreatedAt,
    DateTimeOffset ModifiedAt,
    bool Deleted)
{
    public static HighlightView From(HighlightEntity row) => new(
        row.Id, row.BookId, row.Text, row.Note, row.Color, row.Before, row.After,
        new LocatorView(row.Href, row.SpineIndex, row.Progression, row.TotalProgression),
        row.Chapter, row.CreatedAt, row.ModifiedAt, row.Deleted);
}

public sealed record HighlightResultView(
    Guid Id,
    string Status,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] HighlightView? Highlight,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Message)
{
    public static HighlightResultView From(HighlightOutcome outcome) => new(
        outcome.Id,
        outcome.Status switch
        {
            HighlightStatus.Stored => "stored",
            HighlightStatus.Superseded => "superseded",
            HighlightStatus.NotFound => "not_found",
            _ => "invalid"
        },
        outcome.Highlight is null ? null : HighlightView.From(outcome.Highlight),
        outcome.Message);
}
