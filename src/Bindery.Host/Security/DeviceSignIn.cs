using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Bindery.Host.Security;

/// <summary>What a person agreed to on the connect page, until the device collects it.</summary>
public sealed record DeviceGrant(string Subject, string DeviceName, string Challenge, DateTimeOffset ExpiresAt);

/// <summary>
/// The codes between "the person said yes in a browser" and "the app has its token":
/// OAuth's authorization code with PKCE (docs/CLIENT-API.md §2.2).
/// </summary>
/// <remarks>
/// <para>
/// Any app on a phone can claim the <c>bindery:</c> scheme and catch the code, so the code
/// alone is worth nothing: only whoever made the challenge knows the verifier behind it. A
/// wrong verifier spends the code too, so there is one guess.
/// </para>
/// <para>
/// In memory on purpose. A code lives two minutes; a restart in between costs a second tap.
/// </para>
/// </remarks>
public sealed partial class DeviceSignIn(TimeProvider? clock = null)
{
    public static readonly TimeSpan Lifetime = TimeSpan.FromMinutes(2);

    private readonly TimeProvider _clock = clock ?? TimeProvider.System;
    private readonly ConcurrentDictionary<string, DeviceGrant> _grants = new(StringComparer.Ordinal);

    /// <summary>Whether this is a SHA-256 in unpadded base64url, the only challenge accepted.</summary>
    public static bool IsChallenge(string? value) => value is not null && ChallengeShape().IsMatch(value);

    public string Grant(string subject, string deviceName, string challenge)
    {
        var now = _clock.GetUtcNow();

        foreach (var (stale, grant) in _grants)
        {
            if (grant.ExpiresAt <= now)
            {
                _grants.TryRemove(stale, out _);
            }
        }

        var code = Base64Url(RandomNumberGenerator.GetBytes(32));
        _grants[code] = new DeviceGrant(subject, deviceName, challenge, now + Lifetime);
        return code;
    }

    /// <summary>The grant behind a code, once, for whoever holds its verifier. Otherwise null.</summary>
    public DeviceGrant? Redeem(string? code, string? verifier)
    {
        if (string.IsNullOrEmpty(code) || verifier is null || !VerifierShape().IsMatch(verifier)
            || !_grants.TryRemove(code, out var grant) || grant.ExpiresAt <= _clock.GetUtcNow())
        {
            return null;
        }

        var presented = Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));

        return CryptographicOperations.FixedTimeEquals(
            Encoding.ASCII.GetBytes(presented), Encoding.ASCII.GetBytes(grant.Challenge))
            ? grant
            : null;
    }

    private static string Base64Url(byte[] bytes) =>
        Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    [GeneratedRegex(@"\A[A-Za-z0-9_-]{43}\z")]
    private static partial Regex ChallengeShape();

    [GeneratedRegex(@"\A[A-Za-z0-9_-]{43,128}\z")]
    private static partial Regex VerifierShape();
}
