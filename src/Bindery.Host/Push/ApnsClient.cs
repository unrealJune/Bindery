using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Bindery.Host.Configuration;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Push;

/// <summary>What Apple said about one push.</summary>
public enum ApnsOutcome
{
    Sent,

    /// <summary>The token is no longer this app's on that device. Forget it.</summary>
    Gone,

    /// <summary>Anything else: Apple is unreachable, throttling, or refused our credentials.</summary>
    Failed
}

/// <summary>A notification for a person to see, as Apple's payload.</summary>
public sealed record ApnsAlert(string Title, string Body, string CollapseId, string Thread, Guid Book);

/// <summary>
/// Apple's push service over HTTP/2, authenticated with a provider token (a .p8 key).
/// </summary>
/// <remarks>
/// The framework has everything this needs — HTTP/2 and ECDSA — so the image gains no
/// dependency. The key comes from configuration (a Kubernetes Secret in a real deployment)
/// and is never logged, and neither is a device token: a line here names an outcome and
/// Apple's reason, nothing that addresses a phone.
/// </remarks>
public sealed class ApnsClient(
    IHttpClientFactory clients,
    IOptions<BinderyOptions> options,
    TimeProvider clock,
    ILogger<ApnsClient> logger)
{
    public const string ClientName = "apns";

    public const string Production = "production";

    public const string Development = "development";

    // Apple refuses a provider token older than an hour and throttles one refreshed more
    // often than every twenty minutes.
    private static readonly TimeSpan TokenLifetime = TimeSpan.FromMinutes(40);

    private readonly ApnsOptions _apns = options.Value.Push.Apns;
    private readonly Lock _gate = new();
    private string? _bearer;
    private DateTimeOffset _issuedAt;

    public bool IsConfigured => _apns.IsConfigured;

    public static string HostFor(string environment) =>
        environment == Development ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";

    public async Task<ApnsOutcome> SendAsync(string deviceToken, string environment, ApnsAlert alert, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, $"{HostFor(environment)}/3/device/{deviceToken}")
        {
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionExact,
            Content = new StringContent(Payload(alert), Encoding.UTF8, "application/json")
        };

        request.Headers.TryAddWithoutValidation("authorization", "bearer " + Bearer());
        request.Headers.TryAddWithoutValidation("apns-topic", _apns.Topic);
        request.Headers.TryAddWithoutValidation("apns-push-type", "alert");
        request.Headers.TryAddWithoutValidation("apns-priority", "10");
        request.Headers.TryAddWithoutValidation("apns-collapse-id", alert.CollapseId);
        // A phone that is off for a day still hears about the chapter; after that it is
        // old news, and the app's own sync will have found it.
        request.Headers.TryAddWithoutValidation(
            "apns-expiration", clock.GetUtcNow().AddDays(1).ToUnixTimeSeconds().ToString());

        try
        {
            using var response = await clients.CreateClient(ClientName).SendAsync(request, cancellationToken);

            if (response.IsSuccessStatusCode)
            {
                return ApnsOutcome.Sent;
            }

            var reason = await ReasonAsync(response, cancellationToken);

            if (response.StatusCode == HttpStatusCode.Gone
                || reason is "BadDeviceToken" or "Unregistered" or "DeviceTokenNotForTopic")
            {
                return ApnsOutcome.Gone;
            }

            if (reason is "ExpiredProviderToken" or "InvalidProviderToken")
            {
                lock (_gate)
                {
                    _bearer = null;
                }
            }

            logger.LogWarning("Apple refused a push: {Status} {Reason}", (int)response.StatusCode, reason ?? "(no reason)");
            return ApnsOutcome.Failed;
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or CryptographicException or FormatException)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw;
            }

            logger.LogWarning("could not send a push: {Error}", ex.Message);
            return ApnsOutcome.Failed;
        }
    }

    /// <summary>Apple's payload for <paramref name="alert"/> (CLIENT-API.md §3.7).</summary>
    public static string Payload(ApnsAlert alert) => JsonSerializer.Serialize(new Dictionary<string, object>
    {
        ["aps"] = new Dictionary<string, object>
        {
            ["alert"] = new Dictionary<string, string> { ["title"] = alert.Title, ["body"] = alert.Body },
            ["thread-id"] = alert.Thread,
            // Wakes the app so the chapter is on the device by the time the banner is tapped.
            ["content-available"] = 1
        },
        ["bindery"] = new Dictionary<string, string> { ["book"] = alert.Book.ToString() }
    });

    private string Bearer()
    {
        lock (_gate)
        {
            var now = clock.GetUtcNow();

            if (_bearer is null || now - _issuedAt > TokenLifetime)
            {
                _bearer = Sign(_apns, now);
                _issuedAt = now;
            }

            return _bearer;
        }
    }

    /// <summary>An ES256 JWT naming the team and the key, as Apple's provider tokens are.</summary>
    internal static string Sign(ApnsOptions apns, DateTimeOffset now)
    {
        using var key = ECDsa.Create();
        key.ImportFromPem(apns.ReadPrivateKey());

        var header = Base64Url(JsonSerializer.SerializeToUtf8Bytes(new { alg = "ES256", kid = apns.KeyId }));
        var claims = Base64Url(JsonSerializer.SerializeToUtf8Bytes(new { iss = apns.TeamId, iat = now.ToUnixTimeSeconds() }));
        var signature = key.SignData(
            Encoding.ASCII.GetBytes($"{header}.{claims}"), HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);

        return $"{header}.{claims}.{Base64Url(signature)}";
    }

    private static string Base64Url(byte[] bytes) =>
        Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    private static async Task<string?> ReasonAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        try
        {
            using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(cancellationToken));
            return document.RootElement.TryGetProperty("reason", out var reason) ? reason.GetString() : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }
}
