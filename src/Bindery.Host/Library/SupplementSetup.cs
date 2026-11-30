using Bindery.Core;
using Bindery.Host.Catalog;
using Bindery.Host.Plugins;
using Bindery.Host.Security;

namespace Bindery.Host.Library;

/// <summary>
/// What a supplement said about one book (protocol §3.9 setup), for the book page.
/// </summary>
/// <param name="Status">Its answer, when it gave one.</param>
/// <param name="Problem">Why there is no answer: it is down, slow, or said something unusable.</param>
public sealed record SupplementAnswer(Protocol.SupplementStatus? Status, string? Problem)
{
    public Protocol.SupplementWork? Work => Status?.Registered.OrNull();

    public bool Registered => Work is not null;

    public IReadOnlyList<Protocol.SupplementWork> Candidates => Status is null ? [] : [.. Status.Candidates];

    public IReadOnlyList<Protocol.ConfigField> Fields => Status is null ? [] : [.. Status.Fields];

    public string ValueOf(string key) =>
        Status is not null && Status.Values.TryFind(key).OrNull() is { } value ? value : string.Empty;

    /// <summary>
    /// The current setup as a person reads it — "Channel: #advance" — using each select's own
    /// option label rather than the raw value.
    /// </summary>
    public IReadOnlyList<string> Summary =>
    [
        .. Fields
            .Select(descriptor => (descriptor, value: ValueOf(descriptor.Key)))
            .Where(pair => pair.value.Length > 0)
            .Select(pair =>
            {
                var label = pair.descriptor.Options.FirstOrDefault(option => option.Value == pair.value)?.Label ?? pair.value;
                return $"{pair.descriptor.Label}: {label}";
            })
    ];
}

/// <summary>
/// Registering a book with a supplement from the book's own page (protocol §3.9 setup),
/// instead of hoping its URLs line up with what the supplement was first told.
/// </summary>
/// <remarks>
/// The host renders the plugin's own field descriptors and never learns what they mean —
/// "Discord channel" is Hedgerow's business. Setup changes what every person's copy of the
/// book is built from, so it is admin-only here and the plugin is told the role too.
/// </remarks>
public sealed class SupplementSetup(
    PluginRegistry registry,
    PluginClient client,
    BookSources bookSources,
    CatalogService catalog,
    ILogger<SupplementSetup> logger)
{
    /// <summary>Whether this plugin is installed, usable, and serves setup.</summary>
    public bool Supports(string plugin) => Descriptor(plugin) is not null;

    /// <summary>
    /// Asks every supplement that serves setup what it holds for this book, all at once and
    /// each under its own short timeout, so one slow plugin cannot hold the page.
    /// </summary>
    public async Task<IReadOnlyDictionary<string, SupplementAnswer>> AskAsync(
        Domain.Book book,
        IReadOnlyList<SourceView> sources,
        IEnumerable<string> plugins,
        Person viewer,
        CancellationToken cancellationToken)
    {
        var urls = UrlsOf(book, sources);
        var authors = book.Authors.Select(author => author.Name).ToList();

        var asks = plugins
            .Select(name => (name, descriptor: Descriptor(name)))
            .Where(pair => pair.descriptor is not null)
            .Select(async pair =>
            {
                try
                {
                    var status = await client.SupplementStatusAsync(
                        pair.descriptor!.Entry, book.Id, urls, book.Title, authors, viewer, cancellationToken);
                    return (pair.name, answer: new SupplementAnswer(status, null));
                }
                catch (Exception ex) when (ex is PluginTransportException or HttpRequestException or OperationCanceledException
                                           && !cancellationToken.IsCancellationRequested)
                {
                    logger.LogInformation("{Plugin} did not answer a status request: {Reason}", pair.name, ex.Message);
                    return (pair.name, answer: new SupplementAnswer(null, ex is OperationCanceledException ? "timed out" : "not responding"));
                }
            });

        return (await Task.WhenAll(asks)).ToDictionary(pair => pair.name, pair => pair.answer, StringComparer.Ordinal);
    }

    /// <summary>
    /// Registers the book with a supplement, attached to <paramref name="work"/> (null: a new
    /// work for it), and turns the supplement on for the book. Returns a problem, or null.
    /// </summary>
    public async Task<string?> SetUpAsync(
        Person admin,
        Guid bookId,
        string plugin,
        string? work,
        IReadOnlyDictionary<string, string> values,
        CancellationToken cancellationToken)
    {
        if (!admin.IsAdmin)
        {
            return "Only an admin can set a supplement up: it changes every person's copy of the book.";
        }

        if (Descriptor(plugin) is not { } descriptor)
        {
            return "That supplement is not installed, or cannot be set up from here.";
        }

        var book = await catalog.FindAsync(admin.Subject, bookId, cancellationToken);

        if (book is null)
        {
            return "That book is not on your shelf.";
        }

        var sources = await bookSources.ListAsync(admin.Subject, bookId, cancellationToken);
        var allowed = (await AskAsync(book, sources, [plugin], admin, cancellationToken)).GetValueOrDefault(plugin)?.Fields
                      ?? [];

        // Only the fields the plugin asked for go back to it — never whatever else was posted.
        // An unticked checkbox posts nothing, so a bool field that is absent means "false".
        var sent = allowed
            .Where(descriptor => descriptor.Type.IsBoolField || values.ContainsKey(descriptor.Key))
            .ToDictionary(
                descriptor => descriptor.Key,
                descriptor => descriptor.Type.IsBoolField
                    ? (values.ContainsKey(descriptor.Key) ? "true" : "false")
                    : values[descriptor.Key],
                StringComparer.Ordinal);

        var setup = new Protocol.SupplementSetup(
            bookId.ToString("D"),
            string.IsNullOrWhiteSpace(work) ? null : work.Trim(),
            UrlsOf(book, sources).ToFSharpList(),
            book.Title,
            book.Authors.Select(author => author.Name).ToFSharpList(),
            sent.ToFSharpMap());

        string? refused;

        try
        {
            refused = await client.SetUpSupplementAsync(descriptor.Entry, setup, admin, cancellationToken);
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException && !cancellationToken.IsCancellationRequested)
        {
            return $"{descriptor.DisplayName} did not answer.";
        }

        if (refused is not null)
        {
            return refused;
        }

        return await bookSources.SetSupplementModeAsync(admin.Subject, bookId, plugin, "on", cancellationToken);
    }

    private PluginDescriptor? Descriptor(string plugin) =>
        registry.Usable.FirstOrDefault(candidate => candidate.Name == plugin
                                                    && candidate.Manifest?.Supplement.OrNull() is { Setup: true });

    /// <summary>Every URL the book is known by, followed source first, each once.</summary>
    private static List<string> UrlsOf(Domain.Book book, IReadOnlyList<SourceView> sources) =>
    [
        .. sources.OrderByDescending(source => source.Followed).Select(source => source.Url)
            .Concat(book.SourceUrl.HasValue() ? [book.SourceUrl.Value] : [])
            .Distinct(StringComparer.Ordinal)
    ];
}
