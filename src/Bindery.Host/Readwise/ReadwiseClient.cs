using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rules = Bindery.Core.Readwise;

namespace Bindery.Host.Readwise;

/// <summary>A highlight as Readwise's create endpoint takes it.</summary>
public sealed record ReadwiseHighlight(
    string Text,
    string Title,
    string? Author,
    string? Note,
    int Location,
    DateTimeOffset HighlightedAt);

/// <summary>What came back: a verdict, how long to wait if it said, and the value if there is one.</summary>
public sealed record ReadwiseAnswer<T>(Rules.Verdict Verdict, T? Value = default, TimeSpan? RetryAfter = null);

/// <summary>Where a new highlight ended up. The id is null when Readwise did not say.</summary>
public sealed record ReadwiseCreated(long? Id, long? BookId);

/// <summary>
/// Readwise's public API (https://readwise.io/api_deets), as far as Bindery uses it.
/// </summary>
/// <remarks>
/// Nothing here throws for an HTTP or network failure: every outcome is a verdict, and
/// <c>Bindery.Core.Readwise</c> decides what it means. Bodies are never logged — they are
/// what a person reads and writes.
/// </remarks>
public sealed class ReadwiseClient(IHttpClientFactory clients)
{
    public const string ClientName = "readwise";

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public Task<ReadwiseAnswer<JsonElement>> VerifyAsync(string token, CancellationToken cancellationToken) =>
        SendAsync(token, HttpMethod.Get, "api/v2/auth/", null, cancellationToken);

    /// <summary>
    /// Adds one highlight. Readwise treats the same title, author and text as the same
    /// highlight, so sending one again after a timeout does not make a second.
    /// </summary>
    public async Task<ReadwiseAnswer<ReadwiseCreated>> CreateAsync(string token, ReadwiseHighlight highlight, CancellationToken cancellationToken)
    {
        var body = new
        {
            highlights = new[]
            {
                new
                {
                    highlight.Text,
                    highlight.Title,
                    highlight.Author,
                    highlight.Note,
                    SourceType = "bindery",
                    Category = "books",
                    highlight.Location,
                    LocationType = "order",
                    HighlightedAt = highlight.HighlightedAt.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
                }
            }
        };

        var answer = await SendAsync(token, HttpMethod.Post, "api/v2/highlights/", body, cancellationToken);

        if (!answer.Verdict.IsAccepted)
        {
            return new(answer.Verdict, RetryAfter: answer.RetryAfter);
        }

        long? id = null, book = null;

        if (answer.Value.ValueKind == JsonValueKind.Array && answer.Value.GetArrayLength() > 0
            && answer.Value[0] is { ValueKind: JsonValueKind.Object } first)
        {
            book = Number(first, "id");

            if (first.TryGetProperty("modified_highlights", out var modified)
                && modified.ValueKind == JsonValueKind.Array && modified.GetArrayLength() == 1
                && modified[0].ValueKind == JsonValueKind.Number && modified[0].TryGetInt64(out var value))
            {
                id = value;
            }
        }

        return new(answer.Verdict, new ReadwiseCreated(id, book));
    }

    /// <summary>Finds a highlight already in a Readwise book by its words.</summary>
    public async Task<ReadwiseAnswer<long?>> FindAsync(string token, long bookId, string text, CancellationToken cancellationToken)
    {
        for (var page = 1; page <= 20; page++)
        {
            var answer = await SendAsync(token, HttpMethod.Get, $"api/v2/highlights/?book_id={bookId}&page_size=1000&page={page}", null, cancellationToken);

            if (!answer.Verdict.IsAccepted)
            {
                return new(answer.Verdict, RetryAfter: answer.RetryAfter);
            }

            if (answer.Value.ValueKind != JsonValueKind.Object || !answer.Value.TryGetProperty("results", out var results)
                || results.ValueKind != JsonValueKind.Array)
            {
                break;
            }

            foreach (var item in results.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object && item.TryGetProperty("text", out var words)
                    && words.ValueKind == JsonValueKind.String && words.GetString()!.Trim() == text.Trim())
                {
                    return new(answer.Verdict, Number(item, "id"));
                }
            }

            if (!answer.Value.TryGetProperty("next", out var next) || next.ValueKind != JsonValueKind.String)
            {
                break;
            }
        }

        return new(Rules.Verdict.Accepted);
    }

    /// <summary>Changes what can change about a highlight already there. An empty note clears it.</summary>
    public Task<ReadwiseAnswer<JsonElement>> UpdateAsync(
        string token, long id, string text, string? note, string color, int location, CancellationToken cancellationToken) =>
        SendAsync(token, HttpMethod.Patch, $"api/v2/highlights/{id}/", new { Text = text, Note = note ?? string.Empty, Color = color, Location = location }, cancellationToken);

    public Task<ReadwiseAnswer<JsonElement>> DeleteAsync(string token, long id, CancellationToken cancellationToken) =>
        SendAsync(token, HttpMethod.Delete, $"api/v2/highlights/{id}/", null, cancellationToken);

    private async Task<ReadwiseAnswer<JsonElement>> SendAsync(
        string token, HttpMethod method, string path, object? body, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(method, path);
        request.Headers.Authorization = new AuthenticationHeaderValue("Token", token);

        if (body is not null)
        {
            // Written out first, so that it goes with a length. JsonContent streams without one,
            // and not every server reads such a body.
            request.Content = new ByteArrayContent(JsonSerializer.SerializeToUtf8Bytes(body, Json));
            request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        }

        try
        {
            using var response = await clients.CreateClient(ClientName).SendAsync(request, cancellationToken);
            var verdict = Rules.judge((int)response.StatusCode);
            var retry = response.Headers.RetryAfter is { } after
                ? after.Delta ?? (after.Date is { } date ? date - DateTimeOffset.UtcNow : null)
                : null;

            if (!verdict.IsAccepted || response.StatusCode == HttpStatusCode.NoContent)
            {
                return new(verdict, RetryAfter: retry);
            }

            await using var content = await response.Content.ReadAsStreamAsync(cancellationToken);

            try
            {
                using var document = await JsonDocument.ParseAsync(content, cancellationToken: cancellationToken);
                return new(verdict, document.RootElement.Clone());
            }
            catch (JsonException)
            {
                // Done, with nothing readable to say about it.
                return new(verdict);
            }
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException
            || (ex is OperationCanceledException && !cancellationToken.IsCancellationRequested))
        {
            return new(Rules.Verdict.Later);
        }
    }

    private static long? Number(JsonElement item, string name) =>
        item.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out var number) ? number : null;
}
