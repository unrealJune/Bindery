using System.Collections.Concurrent;
using System.Net;
using System.Security.Cryptography;
using System.Text;

namespace Bindery.Host.Tests;

/// <summary>
/// Apple's push service, as far as the host can tell: it takes what is sent, remembers it,
/// and answers as a test tells it to.
/// </summary>
public sealed class FakeApple : HttpMessageHandler
{
    public const string KeyId = "ABC123DEFG";
    public const string TeamId = "TEAM123456";
    public const string Topic = "com.example.bindery";

    private readonly ECDsa _key = ECDsa.Create(ECCurve.NamedCurves.nistP256);

    public string PrivateKeyPem => _key.ExportPkcs8PrivateKeyPem();

    public sealed record Push(Uri Url, Version Version, IReadOnlyDictionary<string, string> Headers, string Body)
    {
        public string DeviceToken => Url.Segments[^1];
    }

    public ConcurrentQueue<Push> Pushes { get; } = new();

    /// <summary>Device tokens Apple no longer knows: answered <c>410 Unregistered</c>.</summary>
    public ConcurrentDictionary<string, bool> Unregistered { get; } = new(StringComparer.Ordinal);

    public IReadOnlyList<Push> To(string deviceToken) => [.. Pushes.Where(push => push.DeviceToken == deviceToken)];

    /// <summary>Whether a provider token was signed by the key this run configured.</summary>
    public bool Verifies(string bearer)
    {
        var parts = bearer.Split('.');
        return parts.Length == 3 && _key.VerifyData(
            Encoding.ASCII.GetBytes($"{parts[0]}.{parts[1]}"), Decode(parts[2]), HashAlgorithmName.SHA256);
    }

    public static byte[] Decode(string base64Url)
    {
        var padded = base64Url.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(padded.PadRight(padded.Length + (4 - padded.Length % 4) % 4, '='));
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var push = new Push(
            request.RequestUri!,
            request.Version,
            request.Headers.ToDictionary(header => header.Key, header => string.Join(",", header.Value), StringComparer.OrdinalIgnoreCase),
            request.Content is null ? string.Empty : await request.Content.ReadAsStringAsync(cancellationToken));

        Pushes.Enqueue(push);

        return Unregistered.ContainsKey(push.DeviceToken)
            ? new HttpResponseMessage(HttpStatusCode.Gone) { Content = new StringContent("""{"reason":"Unregistered"}""") }
            : new HttpResponseMessage(HttpStatusCode.OK);
    }

    // The client factory disposes handlers it has finished with; this one outlives them.
    protected override void Dispose(bool disposing)
    {
    }
}
