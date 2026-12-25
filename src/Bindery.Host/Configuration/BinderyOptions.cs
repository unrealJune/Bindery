namespace Bindery.Host.Configuration;

/// <summary>
/// Everything Bindery is told at boot. Bound from configuration under "Bindery".
/// </summary>
public sealed class BinderyOptions
{
    public const string SectionName = "Bindery";

    /// <summary>Shown as the catalog title in every OPDS client.</summary>
    public string CatalogTitle { get; set; } = "Bindery";

    public string CatalogSubtitle { get; set; } = "A small self-hosted library";

    /// <summary>
    /// Where books live. This is the source of truth; the database is a rebuildable index.
    /// </summary>
    public string LibraryPath { get; set; } = "/library";

    /// <summary>Where the SQLite file and data-protection keys live.</summary>
    public string DataPath { get; set; } = "/data";

    /// <summary>
    /// Absolute base URL, when Bindery sits behind a proxy that does not forward enough to
    /// reconstruct it. Feed links are relative wherever possible, so this is rarely needed.
    /// </summary>
    public string? PublicBaseUrl { get; set; }

    public int PageSize { get; set; } = 24;

    /// <summary>
    /// Base URL of an OpenTelemetry collector that reading apps are invited to send their
    /// own diagnostics to (docs/CLIENT-API.md §3.1). Empty: clients are told nothing and
    /// send nothing. Bindery itself never sends to it.
    /// </summary>
    public string? ClientTelemetryOtlp { get; set; }

    public AuthOptions Auth { get; set; } = new();

    public DownloadOptions Downloads { get; set; } = new();

    public UpdateOptions Updates { get; set; } = new();

    public UploadOptions Uploads { get; set; } = new();

    public PluginHostOptions Plugins { get; set; } = new();

    public SecurityOptions Security { get; set; } = new();

    public CirculationOptions Circulation { get; set; } = new();

    public ReadwiseOptions Readwise { get; set; } = new();

    public NotificationOptions Notifications { get; set; } = new();

    public PushOptions Push { get; set; } = new();

    public KeyProtectionOptions KeyProtection { get; set; } = new();
}

/// <summary>
/// The certificate that seals the data-protection key ring at rest — see
/// <c>Security/KeyRingProtection.cs</c>. Both paths or neither; PEM files, as a Kubernetes TLS
/// secret mounts them.
/// </summary>
public sealed class KeyProtectionOptions
{
    public string? CertificatePath { get; set; }

    public string? KeyPath { get; set; }

    public bool Enabled => !string.IsNullOrWhiteSpace(CertificatePath) || !string.IsNullOrWhiteSpace(KeyPath);
}

/// <summary>
/// Copying people's highlights to their own Readwise accounts. Each person connects their
/// own; nothing is sent for anyone who has not.
/// </summary>
public sealed class ReadwiseOptions
{
    /// <summary>Whether people may connect an account at all.</summary>
    public bool Enabled { get; set; } = true;

    /// <summary>Whether connected accounts are kept up to date in the background.</summary>
    public bool SyncEnabled { get; set; } = true;

    public string BaseUrl { get; set; } = "https://readwise.io/";

    public TimeSpan SweepInterval { get; set; } = TimeSpan.FromMinutes(1);

    /// <summary>Highlights sent for one person before the next person's turn.</summary>
    public int MaxPerSweep { get; set; } = 200;

    /// <summary>Between requests. Readwise allows 240 a minute.</summary>
    public TimeSpan RequestSpacing { get; set; } = TimeSpan.FromMilliseconds(600);
}

/// <summary>
/// Library holds and loans through circulation plugins — docs/CIRCULATION.md.
/// </summary>
public sealed class CirculationOptions
{
    /// <summary>Whether accounts are synced in the background at all.</summary>
    public bool SyncEnabled { get; set; } = true;

    /// <summary>How stale an account may get before it is synced again.</summary>
    public TimeSpan SyncInterval { get; set; } = TimeSpan.FromMinutes(30);

    /// <summary>How often to look for accounts that are due. Cheap: one indexed query.</summary>
    public TimeSpan SweepInterval { get; set; } = TimeSpan.FromMinutes(5);

    /// <summary>
    /// Accounts synced per sweep. Keeps a long outage from becoming a burst of logins
    /// against one library, which is the kind of traffic that gets an IP refused.
    /// </summary>
    public int MaxPerSweep { get; set; } = 4;

    /// <summary>How long before a pickup deadline to remind someone.</summary>
    public TimeSpan PickupReminder { get; set; } = TimeSpan.FromHours(48);

    /// <summary>How long before a due date to remind someone.</summary>
    public TimeSpan DueReminder { get; set; } = TimeSpan.FromDays(3);

    /// <summary>Finished holds and returned loans kept on the board, newest first.</summary>
    public int HistoryLimit { get; set; } = 50;

    /// <summary>First retry after a sync fails for a transient reason; doubles each time.</summary>
    public TimeSpan RetryDelay { get; set; } = TimeSpan.FromMinutes(10);

    /// <summary>First retry after the library throttles, or after a failure that will not
    /// fix itself in minutes; doubles each time.</summary>
    public TimeSpan SlowRetryDelay { get; set; } = TimeSpan.FromHours(1);

    /// <summary>The longest a failing account waits between attempts.</summary>
    public TimeSpan MaxRetryDelay { get; set; } = TimeSpan.FromHours(6);

    /// <summary>Wait before trying credentials the library refused once, to confirm them.</summary>
    public TimeSpan CredentialRetryDelay { get; set; } = TimeSpan.FromHours(1);

    /// <summary>
    /// Refusals of a card's PIN, since its last good sync, after which syncing stops and the
    /// person is asked. Two: one refusal during a library outage is not evidence, two an
    /// hour apart is — and two is far below any library's lockout threshold.
    /// </summary>
    public int RefusalsBeforeAttention { get; set; } = 2;

    /// <summary>How long a card may go without a good sync before its owner is told.</summary>
    public TimeSpan StalledAfter { get; set; } = TimeSpan.FromHours(24);

    public Bindery.Core.Circulation.SyncPolicy ToPolicy() => new(
        SyncInterval, RetryDelay, SlowRetryDelay, MaxRetryDelay, CredentialRetryDelay,
        RefusalsBeforeAttention, StalledAfter);
}

/// <summary>
/// The host's notification subsystem — docs/CIRCULATION.md §4. Shared by every source that
/// has something to tell a person; plugins never send messages themselves.
/// </summary>
public sealed class NotificationOptions
{
    public EmailOptions Email { get; set; } = new();

    /// <summary>Delivery attempts before a message is marked failed.</summary>
    public int MaxAttempts { get; set; } = 5;

    /// <summary>Base delay between attempts; doubles each time.</summary>
    public TimeSpan RetryDelay { get; set; } = TimeSpan.FromMinutes(1);

    /// <summary>How often the outbox is drained.</summary>
    public TimeSpan PollInterval { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>Delivered and abandoned messages kept, oldest pruned first.</summary>
    public int HistoryLimit { get; set; } = 1000;
}

/// <summary>Telling paired devices that a book has new content — docs/CLIENT-API.md §3.7.</summary>
public sealed class PushOptions
{
    public ApnsOptions Apns { get; set; } = new();
}

/// <summary>
/// Apple's push service, for the iPhone and iPad app. Unset by default: without a key the
/// server offers no <c>push</c> capability and the apps keep to their own background sync.
/// </summary>
public sealed class ApnsOptions
{
    /// <summary>The ten-character id of the APNs key (the <c>XXXXXXXXXX</c> in <c>AuthKey_XXXXXXXXXX.p8</c>).</summary>
    public string? KeyId { get; set; }

    /// <summary>The Apple Developer team the key and the app belong to.</summary>
    public string? TeamId { get; set; }

    /// <summary>The app's bundle id.</summary>
    public string? Topic { get; set; }

    /// <summary>The .p8 file's contents. From a Kubernetes Secret, never values.yaml. Never logged.</summary>
    public string? PrivateKey { get; set; }

    /// <summary>Or where the .p8 file is mounted.</summary>
    public string? PrivateKeyPath { get; set; }

    public bool IsConfigured =>
        !string.IsNullOrWhiteSpace(KeyId) && !string.IsNullOrWhiteSpace(TeamId) && !string.IsNullOrWhiteSpace(Topic)
        && (!string.IsNullOrWhiteSpace(PrivateKey) || !string.IsNullOrWhiteSpace(PrivateKeyPath));

    public string ReadPrivateKey() =>
        !string.IsNullOrWhiteSpace(PrivateKey) ? PrivateKey : File.ReadAllText(PrivateKeyPath!);
}

public sealed class EmailOptions
{
    /// <summary>
    /// Off by default: until an operator configures a mail server, messages are queued and
    /// marked suppressed rather than retried against nothing.
    /// </summary>
    public bool Enabled { get; set; }

    public string? Host { get; set; }

    public int Port { get; set; } = 587;

    /// <summary>
    /// STARTTLS. The framework's SMTP client does not do implicit TLS (port 465), so a
    /// provider that only offers that needs a relay; every mainstream one also offers 587.
    /// </summary>
    public bool UseStartTls { get; set; } = true;

    public string? Username { get; set; }

    /// <summary>From a Kubernetes Secret, never values.yaml. Never logged.</summary>
    public string? Password { get; set; }

    /// <summary>e.g. "Bindery &lt;bindery@example.org&gt;".</summary>
    public string? From { get; set; }

    /// <summary>
    /// Write each message as an .eml file here instead of connecting to a server. For local
    /// development and tests: real mail, inspectable, sent nowhere.
    /// </summary>
    public string? PickupDirectory { get; set; }

    /// <summary>Base URL used in links inside messages; falls back to Bindery:PublicBaseUrl.</summary>
    public string? LinkBaseUrl { get; set; }

    public bool IsConfigured =>
        Enabled && (!string.IsNullOrWhiteSpace(PickupDirectory)
                    || (!string.IsNullOrWhiteSpace(Host) && !string.IsNullOrWhiteSpace(From)));
}

public sealed class SecurityOptions
{
    /// <summary>
    /// Extra origins appended to the CSP <c>form-action</c> list, on top of <c>'self'</c> and
    /// the OIDC authority (which is added automatically — see
    /// <see cref="SecurityHeaders.BuildContentSecurityPolicy"/>).
    /// </summary>
    /// <remarks>
    /// Only needed when a sign-in or sign-out POST is redirected somewhere other than the
    /// authority: an IdP that posts logout to a separate host, or a proxy that bounces the
    /// callback through a third origin. Browsers enforce <c>form-action</c> across the whole
    /// redirect chain, so an origin missing here is a login that dies silently in the browser
    /// with nothing in the server log.
    /// </remarks>
    public IList<string> FormActionSources { get; set; } = new List<string>();
}

/// <summary>Filing a book by hand, rather than through a downloader.</summary>
public sealed class UploadOptions
{
    /// <summary>
    /// Largest file the upload form accepts.
    /// </summary>
    /// <remarks>
    /// Also raises Kestrel's request body ceiling at boot, because a limit the server
    /// rejects at 30 MB regardless of what is configured here would be a lie. Uploading is
    /// behind the UI policy, so the people who can reach it are the people who own the
    /// volume.
    /// </remarks>
    public long MaxBytes { get; set; } = 256L * 1024 * 1024;
}

public enum AuthMode
{
    /// <summary>OIDC for the UI, feed tokens for OPDS. The only mode for a real deployment.</summary>
    Oidc,

    /// <summary>
    /// No authentication at all. For local development. Bindery warns loudly at boot and
    /// keeps warning, because "temporarily" is how this ends up facing the internet.
    /// </summary>
    None
}

public sealed class AuthOptions
{
    public AuthMode Mode { get; set; } = AuthMode.Oidc;

    /// <summary>OIDC authority, e.g. https://login.microsoftonline.com/{tenant}/v2.0.</summary>
    public string? Authority { get; set; }

    public string? ClientId { get; set; }

    public string? ClientSecret { get; set; }

    public IList<string> Scopes { get; set; } = new List<string> { "openid", "profile", "email" };

    /// <summary>
    /// When set, only these subjects or emails may sign in. Empty means anyone the identity
    /// provider lets through, which is usually what a single-tenant IdP already enforces.
    /// </summary>
    public IList<string> AllowedUsers { get; set; } = new List<string>();

    /// <summary>Claim to treat as the display name.</summary>
    public string NameClaim { get; set; } = "name";

    /// <summary>
    /// The claim that says who administers this installation. A group or role claim is the
    /// usual choice; <c>email</c> or <c>sub</c> work too, for an identity provider without
    /// groups.
    /// </summary>
    public string AdminClaim { get; set; } = "groups";

    /// <summary>
    /// Values of <see cref="AdminClaim"/> that make someone an admin, compared without
    /// regard to case. When empty, the earliest person ever seen here is the admin — which
    /// is what a single-person installation upgrading from before shelves already meant.
    /// </summary>
    public IList<string> AdminValues { get; set; } = new List<string>();

    public bool RequireHttpsMetadata { get; set; } = true;

    /// <summary>How long a signed-in browser session lasts.</summary>
    public TimeSpan SessionLifetime { get; set; } = TimeSpan.FromDays(14);
}

public sealed class DownloadOptions
{
    /// <summary>How many downloads run at once, across all plugins.</summary>
    public int Concurrency { get; set; } = 2;

    /// <summary>Attempts for a failure the plugin marked retryable.</summary>
    public int MaxAttempts { get; set; } = 3;

    /// <summary>Base delay for retry backoff; doubles each attempt.</summary>
    public TimeSpan RetryDelay { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>
    /// How long a download may go without producing an event before it is abandoned.
    /// Streaming NDJSON exists to keep this honest — see PLAN.md risk 3.
    /// </summary>
    public TimeSpan IdleTimeout { get; set; } = TimeSpan.FromMinutes(5);

    /// <summary>Hard ceiling on a single artifact, enforced by aborting the read.</summary>
    public long MaxArtifactBytes { get; set; } = 512L * 1024 * 1024;

    /// <summary>Job rows kept after completion, oldest pruned first.</summary>
    public int HistoryLimit { get; set; } = 500;
}

/// <summary>
/// The unattended half of keeping a book current: re-fetching it when the source moves.
/// </summary>
/// <remarks>
/// PLAN.md §10 deferred this to v1.1 pending per-book source tracking. That tracking now
/// exists — every book carries SourceUrl and SourcePlugin — so the scheduler is a loop over
/// it rather than new state. Nothing here writes a schema: "when was this last checked" is
/// derived from the Jobs table, which already records BookId and CreatedAt.
/// </remarks>
public sealed class UpdateOptions
{
    /// <summary>Whether books are re-checked without being asked.</summary>
    public bool Enabled { get; set; } = true;

    /// <summary>
    /// How stale a book's last check may get before it is due again. This is per book, not
    /// a global cadence: the sweep runs far more often and simply picks up whatever has
    /// aged past this.
    /// </summary>
    public TimeSpan Interval { get; set; } = TimeSpan.FromHours(6);

    /// <summary>How often to look for due books. Cheap: one indexed query.</summary>
    public TimeSpan SweepInterval { get; set; } = TimeSpan.FromMinutes(15);

    /// <summary>
    /// Books queued per sweep. A ceiling rather than a target — it keeps a library that has
    /// been offline for a week from enqueueing every book at once and hammering one site.
    /// </summary>
    public int MaxPerSweep { get; set; } = 4;

    /// <summary>
    /// Smallest gap between two notification-driven updates of the same book (§3.7). A
    /// plugin ingesting a burst of files should debounce on its side too; this is the
    /// backstop for when it does not. A hint inside the gap is declined with a
    /// <c>retryAfter</c>, never dropped, so this bounds how often a book is rebuilt — not how
    /// long a new chapter can wait.
    /// </summary>
    public TimeSpan NotifyDebounce { get; set; } = TimeSpan.FromMinutes(1);

    /// <summary>
    /// Absolute URL advertised to plugins as the notification endpoint. Defaults to
    /// loopback because plugins run as sidecars sharing the pod's network namespace: the
    /// call never leaves the pod, so it needs no TLS, no ingress rule, and no exposure of
    /// this endpoint to the internet. A `service`-mode plugin on another host needs this
    /// set to a reachable absolute URL.
    /// </summary>
    public string NotifyUrl { get; set; } = "http://127.0.0.1:8080/bindery/v1/notify";
}

public sealed class PluginHostOptions
{
    /// <summary>
    /// The shared bearer token sent to every plugin. Comes from a Kubernetes Secret in a
    /// real deployment.
    /// </summary>
    public string? Token { get; set; }

    /// <summary>How often a cached manifest is refreshed.</summary>
    public TimeSpan ManifestRefresh { get; set; } = TimeSpan.FromMinutes(15);

    /// <summary>
    /// First retry after a plugin turns out unreachable — typically a sidecar still starting
    /// when Bindery boots. Doubles on each failure up to <see cref="ManifestRetryMax"/>.
    /// </summary>
    public TimeSpan ManifestRetry { get; set; } = TimeSpan.FromSeconds(2);

    public TimeSpan ManifestRetryMax { get; set; } = TimeSpan.FromMinutes(1);

    public TimeSpan ProbeTimeout { get; set; } = TimeSpan.FromSeconds(5);

    public TimeSpan ManifestTimeout { get; set; } = TimeSpan.FromSeconds(10);

    public TimeSpan ActionTimeout { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>Largest fragment the UI proxy will forward, in bytes.</summary>
    public int MaxFragmentBytes { get; set; } = 512 * 1024;

    /// <summary>
    /// Largest sandboxed UI response the proxy will forward, in bytes.
    /// </summary>
    /// <remarks>
    /// Higher than <see cref="MaxFragmentBytes"/> because a sandboxed plugin serves its own
    /// subresources through this path — scripts, stylesheets, fonts, images — not just a
    /// snippet of markup.
    /// </remarks>
    public int MaxSandboxedBytes { get; set; } = 4 * 1024 * 1024;

    public TimeSpan FragmentTimeout { get; set; } = TimeSpan.FromSeconds(15);

    /// <summary>
    /// The registry. In Kubernetes this is rendered into a ConfigMap by the Helm chart and
    /// read at boot; there is no filesystem scan and no discovery magic.
    /// </summary>
    public IList<PluginEntry> Registry { get; set; } = new List<PluginEntry>();
}

public sealed class PluginEntry
{
    /// <summary>
    /// Must match the plugin's own manifest name. A mismatch is a configuration error and
    /// is reported as one rather than silently trusting either side.
    /// </summary>
    public string Name { get; set; } = string.Empty;

    public bool Enabled { get; set; } = true;

    /// <summary>Base URL, e.g. http://127.0.0.1:8080 for a sidecar.</summary>
    public string BaseUrl { get; set; } = string.Empty;

    /// <summary>Overrides the shared token for this plugin only.</summary>
    public string? Token { get; set; }
}
