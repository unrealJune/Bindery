using System.Security.Claims;
using Bindery.Host.Catalog;
using Bindery.Host.Downloads;
using Bindery.Host.Library;
using Bindery.Host.Plugins;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;

namespace Bindery.Host.Endpoints;

/// <summary>
/// The JSON API. Thin by design: every handler here calls a service and shapes a response.
/// </summary>
public static class ApiEndpoints
{
    public static IEndpointRouteBuilder MapApi(this IEndpointRouteBuilder builder)
    {
        var api = builder.MapGroup("/api")
            .RequireAuthorization(AuthPolicies.UseUi)
            .WithTags("API");

        // ------------------------------------------------------------ downloads

        api.MapPost("/downloads", async (
            [FromBody] EnqueueRequest request,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var result = await downloads.EnqueueAsync(request.Url, user.Identity?.Name, request.Plugin, ct, Identity.SubjectOf(user));

            return result.Accepted
                ? Results.Created($"/api/downloads/{result.Job!.Id}", JobView.From(result.Job))
                : Results.BadRequest(new { error = result.Problem });
        });

        api.MapGet("/downloads", async (DownloadService downloads, ClaimsPrincipal user, int? limit, CancellationToken ct) =>
            Results.Ok((await downloads.RecentAsync(Person.Of(user), Math.Clamp(limit ?? 50, 1, 500), ct))
                .Select(job => JobView.From(job))));

        api.MapGet("/downloads/{id:guid}", async (Guid id, DownloadService downloads, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var job = await downloads.FindAsync(Person.Of(user), id, ct);
            return job is null ? Results.NotFound() : Results.Ok(JobView.From(job, includeLog: true));
        });

        api.MapDelete("/downloads/{id:guid}", async (Guid id, DownloadService downloads, ClaimsPrincipal user, CancellationToken ct) =>
            await downloads.CancelAsync(Person.Of(user), id, ct) ? Results.NoContent() : Results.NotFound());

        api.MapPost("/downloads/{id:guid}/retry", async (Guid id, DownloadService downloads, ClaimsPrincipal user, CancellationToken ct) =>
            await downloads.RetryAsync(Person.Of(user), id, ct) ? Results.Accepted() : Results.NotFound());

        // ------------------------------------------------------------ books
        // Every book route is the caller's own shelf. Someone else's book is a 404.

        api.MapGet("/books", async (CatalogService catalog, ClaimsPrincipal user, string? q, int? page, int? size, CancellationToken ct) =>
        {
            var pageSize = Math.Clamp(size ?? 24, 1, 200);
            var index = Math.Max(0, page ?? 0);
            var owner = Identity.SubjectOf(user);

            var result = string.IsNullOrWhiteSpace(q)
                ? await catalog.RecentAsync(owner, index, pageSize, ct)
                : await catalog.SearchAsync(owner, q, index, pageSize, ct);

            return Results.Ok(new
            {
                total = result.Total,
                page = result.PageIndex,
                pageCount = result.PageCount,
                items = result.Items.Select(BookView.From)
            });
        });

        api.MapGet("/books/{id:guid}", async (Guid id, CatalogService catalog, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var book = await catalog.FindAsync(Identity.SubjectOf(user), id, ct);
            return book is null ? Results.NotFound() : Results.Ok(BookView.From(book));
        });

        api.MapDelete("/books/{id:guid}", async (Guid id, LibraryWriter writer, ClaimsPrincipal user, CancellationToken ct) =>
            await writer.DeleteAsync(id, Identity.SubjectOf(user), ct) ? Results.NoContent() : Results.NotFound());

        api.MapPost("/books/{id:guid}/refresh", async (
            Guid id,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var result = await downloads.EnqueueUpdateAsync(id, user.Identity?.Name, ct, Identity.SubjectOf(user));

            return result.Accepted
                ? Results.Accepted($"/api/downloads/{result.Job!.Id}", JobView.From(result.Job))
                : Results.BadRequest(new { error = result.Problem });
        });

        // ------------------------------------------------------------ sources and duplicates

        api.MapGet("/books/{id:guid}/sources", async (
            Guid id, BookSources sources, ShelfService shelves, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var owner = Identity.SubjectOf(user);
            return await shelves.HasAsync(id, owner, ct)
                ? Results.Ok(await sources.ListAsync(owner, id, ct))
                : Results.NotFound();
        });

        // Download a URL into this book through any plugin: the way to give a book a second
        // source, or to refresh it from somewhere other than where it is followed.
        api.MapPost("/books/{id:guid}/sources", async (
            Guid id,
            [FromBody] AddSourceRequest request,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var result = await downloads.EnqueueIntoBookAsync(
                id, request.Url, request.Plugin, request.Follow, user.Identity?.Name, ct, Identity.SubjectOf(user));

            return result.Accepted
                ? Results.Accepted($"/api/downloads/{result.Job!.Id}", JobView.From(result.Job))
                : Results.BadRequest(new { error = result.Problem });
        });

        // Switch which source updates come from. By default the switch also fetches from the
        // newly followed source, so the book's files come from where it is now followed.
        api.MapPost("/books/{id:guid}/sources/{sourceId:int}/follow", async (
            Guid id,
            int sourceId,
            bool? fetch,
            BookSources sources,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var problem = await sources.FollowAsync(Identity.SubjectOf(user), id, sourceId, ct);

            if (problem is not null)
            {
                return Results.BadRequest(new { error = problem });
            }

            if (fetch == false)
            {
                return Results.NoContent();
            }

            var queued = await downloads.EnqueueSourceAsync(id, sourceId, follow: true, user.Identity?.Name, ct, Identity.SubjectOf(user));
            return queued.Accepted
                ? Results.Accepted($"/api/downloads/{queued.Job!.Id}", JobView.From(queued.Job))
                : Results.BadRequest(new { error = queued.Problem });
        });

        api.MapPost("/books/{id:guid}/sources/{sourceId:int}/fetch", async (
            Guid id,
            int sourceId,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var queued = await downloads.EnqueueSourceAsync(id, sourceId, follow: false, user.Identity?.Name, ct, Identity.SubjectOf(user));
            return queued.Accepted
                ? Results.Accepted($"/api/downloads/{queued.Job!.Id}", JobView.From(queued.Job))
                : Results.BadRequest(new { error = queued.Problem });
        });

        api.MapDelete("/books/{id:guid}/sources/{sourceId:int}", async (
            Guid id, int sourceId, BookSources sources, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var problem = await sources.RemoveAsync(Identity.SubjectOf(user), id, sourceId, ct);
            return problem is null ? Results.NoContent() : Results.BadRequest(new { error = problem });
        });

        // ------------------------------------------------------------ supplements (protocol 3.9)

        api.MapGet("/books/{id:guid}/supplements", async (
            Guid id, BookSources sources, ShelfService shelves, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var owner = Identity.SubjectOf(user);
            return await shelves.HasAsync(id, owner, ct)
                ? Results.Ok(await sources.SupplementsAsync(owner, id, ct))
                : Results.NotFound();
        });

        // auto | on | off for one supplement on one book. Like following a source, the change
        // re-fetches by default so the files reflect it; ?fetch=false only records it.
        api.MapPut("/books/{id:guid}/supplements/{plugin}", async (
            Guid id,
            string plugin,
            [FromBody] SupplementModeRequest request,
            bool? fetch,
            BookSources sources,
            DownloadService downloads,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var problem = await sources.SetSupplementModeAsync(Identity.SubjectOf(user), id, plugin, request.Mode, ct);

            if (problem is not null)
            {
                return Results.BadRequest(new { error = problem });
            }

            if (fetch == false)
            {
                return Results.NoContent();
            }

            var queued = await downloads.EnqueueUpdateAsync(id, user.Identity?.Name, ct, Identity.SubjectOf(user));
            return queued.Accepted
                ? Results.Accepted($"/api/downloads/{queued.Job!.Id}", JobView.From(queued.Job))
                : Results.BadRequest(new { error = queued.Problem });
        });

        api.MapGet("/books/{id:guid}/duplicates", async (
            Guid id, BookSources sources, ShelfService shelves, ClaimsPrincipal user, CancellationToken ct) =>
        {
            var owner = Identity.SubjectOf(user);
            return await shelves.HasAsync(id, owner, ct)
                ? Results.Ok(await sources.DuplicatesAsync(owner, id, ct))
                : Results.NotFound();
        });

        // Fold another book into this one. This book keeps its id, so ereaders and feeds
        // that know it keep working; `keep` decides whose files and description survive.
        api.MapPost("/books/{id:guid}/merge", async (
            Guid id,
            [FromBody] MergeRequest request,
            LibraryWriter writer,
            ClaimsPrincipal user,
            CancellationToken ct) =>
        {
            var keep = string.Equals(request.Keep, "other", StringComparison.OrdinalIgnoreCase)
                ? MergeKeep.Other
                : MergeKeep.Target;

            var result = await writer.MergeAsync(Identity.SubjectOf(user), id, request.Other, keep, request.Follow, ct);
            return result.Merged ? Results.Ok(new { id, title = result.Title }) : Results.BadRequest(new { error = result.Problem });
        });

        // ------------------------------------------------------------ library

        api.MapPost("/library/scan", async (LibraryScanner scanner, CancellationToken ct) =>
            Results.Ok(await scanner.ScanAsync(ct)))
            .RequireAuthorization(AuthPolicies.Admin);

        // The form is read off HttpContext rather than bound with [FromForm]: minimal-API
        // form binding demands the antiforgery middleware, which Bindery does not run
        // because Razor Pages and the plugin proxy each handle their own token.
        api.MapPost("/library/upload", async (HttpContext context, LibraryWriter writer, ClaimsPrincipal user, CancellationToken ct) =>
        {
            if (!context.Request.HasFormContentType)
            {
                return Results.BadRequest(new { error = "Expected a multipart form with a 'file' part." });
            }

            var form = await context.Request.ReadFormAsync(ct);
            var file = form.Files.GetFile("file") ?? form.Files.FirstOrDefault();

            if (file is null || file.Length == 0)
            {
                return Results.BadRequest(new { error = "No file was uploaded." });
            }

            await using var content = file.OpenReadStream();

            var result = await writer.ImportAsync(
                Identity.SubjectOf(user), content, file.FileName, form["title"], form["author"], ct);

            return result.Accepted
                ? Results.Created($"/api/books/{result.BookId}", new
                {
                    id = result.BookId,
                    title = result.Title,
                    alreadyHeld = result.AlreadyHeld
                })
                : Results.BadRequest(new { error = result.Problem });
        });

        // ------------------------------------------------------------ plugins

        api.MapGet("/plugins", (PluginRegistry registry) =>
            Results.Ok(registry.All.Select(PluginView.From)));

        api.MapPost("/plugins/{name}/refresh", async (string name, PluginRegistry registry, CancellationToken ct) =>
        {
            var descriptor = registry.Find(name);

            if (descriptor is null)
            {
                return Results.NotFound();
            }

            return Results.Ok(PluginView.From(await registry.RefreshAsync(descriptor.Entry, ct)));
        })
        .RequireAuthorization(AuthPolicies.Admin);

        api.MapPost("/plugins/{name}/actions/{action}", async (
            string name,
            string action,
            [FromBody] Dictionary<string, string> input,
            PluginActionService actions,
            ClaimsPrincipal user,
            CancellationToken ct) =>
            Results.Ok(await actions.InvokeAsync(name, action, input, Person.Of(user), ct)));

        return builder;
    }
}

public sealed record EnqueueRequest(string Url, string? Plugin);

/// <summary>Body of <c>PUT /api/books/{id}/supplements/{plugin}</c>: <c>auto</c>, <c>on</c>, or <c>off</c>.</summary>
public sealed record SupplementModeRequest(string Mode);

public sealed record AddSourceRequest(string Url, string? Plugin, bool Follow);

/// <summary><c>keep</c> is "target" (default) or "other"; <c>follow</c> follows the other book's source.</summary>
public sealed record MergeRequest(Guid Other, string? Keep, bool Follow);

public sealed record JobView(
    Guid Id,
    string Url,
    string? Plugin,
    string Status,
    double Percent,
    string? Message,
    DateTimeOffset CreatedAt,
    DateTimeOffset? CompletedAt,
    int Attempts,
    string? ErrorCode,
    string? ErrorMessage,
    Guid? BookId,
    IReadOnlyList<JobLogView>? Log)
{
    public static JobView From(Data.DownloadJobEntity job, bool includeLog = false) =>
        new(
            job.Id,
            job.Url,
            job.PluginName,
            job.Status.ToString().ToLowerInvariant(),
            Math.Round(job.Percent, 1),
            job.Message,
            job.CreatedAt,
            job.CompletedAt,
            job.Attempts,
            job.ErrorCode,
            job.ErrorMessage,
            job.BookId,
            includeLog ? [.. job.Log.Select(entry => new JobLogView(entry.At, entry.Level, entry.Message))] : null);
}

public sealed record JobLogView(DateTimeOffset At, string Level, string Message);

public sealed record BookView(
    Guid Id,
    string Title,
    IReadOnlyList<string> Authors,
    string? Series,
    double? SeriesIndex,
    string? Summary,
    IReadOnlyList<string> Tags,
    int? Chapters,
    string? SourceUrl,
    string? SourcePlugin,
    DateTimeOffset Added,
    DateTimeOffset Updated,
    bool HasCover,
    IReadOnlyList<BookFileView> Files)
{
    public static BookView From(Core.Domain.Book book) =>
        new(
            book.Id,
            book.Title,
            [.. book.Authors.AsList().Select(author => author.Name)],
            book.Series.OrNull()?.Name,
            book.Series.OrNull()?.Index.OrNullable(),
            book.Summary.OrNull(),
            [.. book.Tags.AsList()],
            book.Chapters.OrNullable(),
            book.SourceUrl.OrNull(),
            book.SourcePlugin.OrNull(),
            book.Added,
            book.Updated,
            book.HasCover,
            [.. book.Files.AsList().Select(file => new BookFileView(file.Format, file.SizeBytes))]);
}

public sealed record BookFileView(string Format, long SizeBytes);

public sealed record PluginView(
    string Name,
    string DisplayName,
    string? Version,
    bool Healthy,
    string? Error,
    DateTimeOffset? RefreshedAt,
    int Patterns,
    string UiMode,
    IReadOnlyList<string> Actions)
{
    public static PluginView From(PluginDescriptor descriptor) =>
        new(
            descriptor.Name,
            descriptor.DisplayName,
            descriptor.Manifest?.Version,
            descriptor.IsUsable,
            descriptor.Error,
            descriptor.RefreshedAt,
            descriptor.Compiled?.Patterns.Length ?? 0,
            descriptor.Manifest?.Ui.Mode.Wire ?? "declarative",
            [.. (descriptor.Manifest?.Actions.AsList() ?? []).Select(action => action.Name)]);
}
