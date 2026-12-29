using System.Security.Claims;
using System.Text.Json;
using Bindery.Host.Catalog;
using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Bindery.Host.Downloads;
using Bindery.Host.Library;
using Bindery.Host.Opds;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;
using Microsoft.Net.Http.Headers;

namespace Bindery.Host.Endpoints;

/// <summary>
/// The client API: what a native reading app syncs against. The contract is
/// <c>docs/CLIENT-API.md</c>, and it is normative — change it there first.
/// </summary>
/// <remarks>
/// Under the catalog policy, like OPDS, and for the same reason: the credential is one a
/// device holds. Everything here reads the caller's own shelf or writes the caller's own
/// reading positions and highlights. One thing changes the library, <c>POST /ingest</c>, and
/// only for a device whose owner signed in on it and agreed to that.
/// </remarks>
public static class ClientApiEndpoints
{
    public const string Prefix = "/client";

    public const string V1 = Prefix + "/v1";

    public const string ApiVersion = "1.3";

    private const int MaxHrefLength = 400;

    public static IEndpointRouteBuilder MapClientApi(this IEndpointRouteBuilder builder)
    {
        var api = builder.MapGroup(V1)
            .RequireAuthorization(AuthPolicies.ReadCatalog)
            .WithTags("Client API");

        api.MapGet("/", async (ClaimsPrincipal user, BinderyDbContext db, IOptions<BinderyOptions> options, CancellationToken ct) =>
        {
            var subject = Identity.SubjectOf(user);
            var person = await db.Users.AsNoTracking().FirstOrDefaultAsync(row => row.Subject == subject, ct);
            var isToken = user.FindFirstValue(BinderyClaims.TokenId) is not null;

            return Results.Ok(new SessionView(
                new ApiInfo(ApiVersion),
                new ServerInfo(options.Value.CatalogTitle, ThisAssembly.Version),
                new AccountInfo(person?.DisplayName),
                new SessionDeviceInfo(ReadProgressService.TokenIdOf(user), isToken ? user.Identity?.Name : null, Identity.CanAddBooks(user)),
                ["progress", "highlights", "ingest"],
                TelemetryInfo.From(options.Value.ClientTelemetryOtlp)));
        });

        api.MapGet("/library", async (HttpContext context, ClaimsPrincipal user, ClientShelf shelf, CancellationToken ct) =>
        {
            var (revision, count) = await shelf.RevisionAsync(Identity.SubjectOf(user), ct);
            var etag = new EntityTagHeaderValue($"\"{revision}\"");

            context.Response.Headers.ETag = etag.ToString();
            context.Response.Headers.CacheControl = "private, no-cache";

            var presented = context.Request.GetTypedHeaders().IfNoneMatch;

            return presented.Any(candidate => candidate.Compare(etag, useStrongComparison: false))
                ? Results.StatusCode(StatusCodes.Status304NotModified)
                : Results.Ok(new LibraryView(revision, count));
        });

        api.MapGet("/books", async (ClaimsPrincipal user, ClientShelf shelf, int? page, int? size, CancellationToken ct) =>
        {
            var owner = Identity.SubjectOf(user);
            var (revision, _) = await shelf.RevisionAsync(owner, ct);
            var result = await shelf.PageAsync(owner, Math.Max(0, page ?? 0), Math.Clamp(size ?? 100, 1, 500), ct);

            return Results.Ok(new BookPageView(
                revision, result.Total, result.PageIndex, result.PageCount, [.. result.Items.Select(ClientBookView.From)]));
        });

        api.MapGet("/books/{id:guid}", async (Guid id, ClaimsPrincipal user, CatalogService catalog, CancellationToken ct) =>
        {
            var book = await catalog.FindAsync(Identity.SubjectOf(user), id, ct);
            return book is null ? NotFound() : Results.Ok(ClientBookView.From(book));
        });

        api.MapGet("/books/{id:guid}/files/{format}", (
            Guid id, string format, ClaimsPrincipal user, CatalogService catalog, LibraryStore library, CancellationToken ct) =>
            OpdsEndpoints.DownloadAsync(id, format, user, catalog, library, ct));

        api.MapGet("/books/{id:guid}/cover", (
            Guid id, ClaimsPrincipal user, CatalogService catalog, LibraryStore library, CancellationToken ct) =>
            OpdsEndpoints.ImageAsync(id, user, catalog, library, ct));

        // ------------------------------------------------------------ reading positions (§4)

        api.MapGet("/progress", async (ClaimsPrincipal user, ReadProgressService progress, CancellationToken ct) =>
        {
            var mine = ReadProgressService.TokenIdOf(user);
            var rows = await progress.LatestAsync(Identity.SubjectOf(user), ct);
            return Results.Ok(new { items = rows.Select(row => PositionView.From(row, mine)) });
        });

        api.MapGet("/books/{id:guid}/progress", async (Guid id, ClaimsPrincipal user, ReadProgressService progress, CancellationToken ct) =>
        {
            var row = await progress.LatestAsync(Identity.SubjectOf(user), id, ct);
            return row is null ? NotFound() : Results.Ok(PositionView.From(row, ReadProgressService.TokenIdOf(user)));
        });

        api.MapPut("/books/{id:guid}/progress", async (
            Guid id,
            [FromBody] PositionWrite? body,
            ClaimsPrincipal user,
            ReadProgressService progress,
            CancellationToken ct) =>
        {
            if (Problem(body?.Locator) is { } problem)
            {
                return Results.BadRequest(new ErrorView("invalid_locator", problem));
            }

            var owner = Identity.SubjectOf(user);
            var mine = ReadProgressService.TokenIdOf(user);
            var locator = body!.Locator!;

            var stored = await progress.RecordAsync(
                owner,
                id,
                mine,
                JsonSerializer.Serialize(locator, JsonSerializerOptions.Web),
                locator.TotalProgression,
                user.FindFirstValue(BinderyClaims.TokenId) is null ? null : user.Identity?.Name,
                body.ReadAt ?? DateTimeOffset.UtcNow,
                ct);

            if (!stored)
            {
                return NotFound();
            }

            var latest = await progress.LatestAsync(owner, id, ct);
            return Results.Ok(PositionView.From(latest!, mine));
        });

        api.MapHighlights();

        // ------------------------------------------------------------ adding books (§7)

        api.MapPost("/ingest", async (
            [FromBody] IngestRequest? body,
            ClaimsPrincipal user,
            BinderyDbContext db,
            DownloadService downloads,
            CancellationToken ct) =>
        {
            if (!Identity.CanAddBooks(user))
            {
                return Results.Json(
                    new ErrorView("not_allowed", "This device can't add books. Sign in on it to let it."),
                    statusCode: StatusCodes.Status403Forbidden);
            }

            // A token's own name is the device's; the download belongs to the person.
            var owner = Identity.SubjectOf(user);
            var person = await db.Users.AsNoTracking().FirstOrDefaultAsync(row => row.Subject == owner, ct);
            var result = await downloads.EnqueueAsync(
                body?.Url ?? string.Empty, person?.DisplayName ?? user.Identity?.Name, null, ct, owner);

            return result.Accepted
                ? Results.Json(new IngestView(result.Job!.Id), statusCode: StatusCodes.Status202Accepted)
                : Results.BadRequest(new ErrorView("not_accepted", result.Problem!));
        });

        // ------------------------------------------------------------ signing in (§2.2)

        // Anonymous because its whole purpose is to hand out the credential; the code and the
        // verifier are what it checks. Outside /client: the page before it needs a session.
        builder.MapPost("/connect/token", async (
            [FromBody] TokenRequest? body,
            HttpContext context,
            DeviceSignIn signIn,
            FeedTokenService tokens,
            CancellationToken ct) =>
        {
            context.Response.Headers.CacheControl = "no-store";

            if (signIn.Redeem(body?.Code, body?.Verifier) is not { } grant)
            {
                return Results.BadRequest(new ErrorView("invalid_code", "That sign-in has expired or was already used. Start again."));
            }

            var issued = await tokens.IssueAsync(grant.DeviceName, grant.Subject, ct, canAddBooks: true);
            return Results.Ok(new TokenView(issued.Secret));
        })
        .AllowAnonymous()
        .WithTags("Client API");

        return builder;
    }

    private static IResult NotFound() =>
        Results.NotFound(new ErrorView("not_found", "That book is not on your shelf."));

    private static string? Problem(LocatorView? locator) => locator switch
    {
        null => "A locator is required.",
        { SpineIndex: < 0 } => "spineIndex cannot be negative.",
        { Progression: < 0 or > 1 } or { Progression: double.NaN } => "progression must be between 0 and 1.",
        { TotalProgression: < 0 or > 1 } or { TotalProgression: double.NaN } => "totalProgression must be between 0 and 1.",
        { Href.Length: > MaxHrefLength } => $"href is longer than {MaxHrefLength} characters.",
        _ => null
    };
}

public sealed record ErrorView(string Error, string Message);

public sealed record SessionView(
    ApiInfo Api,
    ServerInfo Server,
    AccountInfo Account,
    SessionDeviceInfo Device,
    IReadOnlyList<string> Capabilities,
    [property: System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
    TelemetryInfo? Telemetry);

/// <summary>Where clients may send their own diagnostics (docs/CLIENT-API.md §3.1).</summary>
public sealed record TelemetryInfo(string Otlp)
{
    /// <summary>Only a whole http(s) address is passed on; anything else is as good as unset.</summary>
    public static TelemetryInfo? From(string? configured) =>
        Uri.TryCreate(configured?.Trim(), UriKind.Absolute, out var uri) && (uri.Scheme == Uri.UriSchemeHttps || uri.Scheme == Uri.UriSchemeHttp)
            ? new TelemetryInfo(uri.ToString().TrimEnd('/'))
            : null;
}

public sealed record ApiInfo(string Version);

public sealed record ServerInfo(string Name, string Version);

public sealed record AccountInfo(string? DisplayName);

public sealed record DeviceInfo(Guid Id, string? Name);

/// <summary>The token making the request, and what it may do.</summary>
public sealed record SessionDeviceInfo(Guid Id, string? Name, bool CanAddBooks);

public sealed record IngestRequest(string? Url);

public sealed record IngestView(Guid Id);

public sealed record TokenRequest(string? Code, string? Verifier);

public sealed record TokenView(string Token);

public sealed record LibraryView(string Revision, int BookCount);

public sealed record BookPageView(string Revision, int Total, int Page, int PageCount, IReadOnlyList<ClientBookView> Items);

public sealed record ClientBookView(
    Guid Id,
    string Revision,
    string Title,
    string SortTitle,
    IReadOnlyList<string> Authors,
    ClientSeriesView? Series,
    string? Summary,
    string? Language,
    IReadOnlyList<string> Tags,
    int? Chapters,
    DateTimeOffset? Published,
    DateTimeOffset AddedAt,
    DateTimeOffset UpdatedAt,
    ClientSourceView? Source,
    ClientLinkView? Cover,
    IReadOnlyList<ClientFileView> Files)
{
    public static ClientBookView From(Core.Domain.Book book)
    {
        var root = $"{ClientApiEndpoints.V1}/books/{book.Id}";
        var series = book.Series.OrNull();
        var source = book.SourceUrl.OrNull();

        return new(
            book.Id,
            ClientShelf.RevisionOf(book),
            book.Title,
            book.SortTitle,
            [.. book.Authors.AsList().Select(author => author.Name)],
            series is null ? null : new ClientSeriesView(series.Name, series.Index.OrNullable()),
            book.Summary.OrNull(),
            book.Language.OrNull(),
            [.. book.Tags.AsList()],
            book.Chapters.OrNullable(),
            book.Published.OrNullable(),
            book.Added,
            book.Updated,
            source is null ? null : new ClientSourceView(source, book.SourcePlugin.OrNull()),
            book.HasCover ? new ClientLinkView($"{root}/cover") : null,
            [.. book.Files.AsList().Select(file => new ClientFileView(
                file.Format, file.ContentType, file.SizeBytes, file.Sha256, $"{root}/files/{file.Format}"))]);
    }
}

public sealed record ClientSeriesView(string Name, double? Index);

public sealed record ClientSourceView(string Url, string? Plugin);

public sealed record ClientLinkView(string Href);

public sealed record ClientFileView(string Format, string ContentType, long SizeBytes, string Sha256, string Href);

/// <summary>A place in an EPUB any reader can resolve (docs/CLIENT-API.md §4.1).</summary>
public sealed record LocatorView(string? Href, int SpineIndex, double Progression, double TotalProgression);

public sealed record PositionWrite(LocatorView? Locator, DateTimeOffset? ReadAt);

public sealed record PositionView(
    Guid BookId,
    LocatorView? Locator,
    double? Percentage,
    DateTimeOffset ReadAt,
    DeviceInfo Device,
    bool Mine)
{
    public static PositionView From(ReadProgressService.DevicePosition position, Guid caller)
    {
        var row = position.Row;

        return new(
            row.BookId,
            ParseLocator(row.Progress),
            row.Percentage,
            row.UpdatedAt,
            new DeviceInfo(row.TokenId, position.TokenName ?? row.Device),
            row.TokenId == caller);
    }

    /// <summary>
    /// The stored string as a locator, when this API wrote it. A kosync reader shares the
    /// table and stores its own notation — an xpointer, a page — which is not one.
    /// </summary>
    private static LocatorView? ParseLocator(string stored)
    {
        if (!stored.StartsWith('{'))
        {
            return null;
        }

        try
        {
            return JsonSerializer.Deserialize<LocatorView>(stored, JsonSerializerOptions.Web);
        }
        catch (JsonException)
        {
            return null;
        }
    }
}
