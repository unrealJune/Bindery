using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Bindery.Host.Configuration;
using Bindery.Host.Security;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;

namespace Bindery.Host.Tests;

/// <summary>
/// Sealing a key ring that was written in the clear — the one-way change that runs on the
/// first start after key protection is configured, against the only copy of every key.
/// </summary>
public sealed class KeyRingProtectionTests : IDisposable
{
    private readonly DirectoryInfo _root = Directory.CreateTempSubdirectory("bindery-keyring-test-");

    public void Dispose() => _root.Delete(recursive: true);

    private DirectoryInfo Keys => new(Path.Combine(_root.FullName, "keys"));

    private static IDataProtector Protector(DirectoryInfo keys, X509Certificate2? certificate)
    {
        var services = new ServiceCollection();
        services.AddLogging();
        var builder = services.AddDataProtection().SetApplicationName("Bindery").PersistKeysToFileSystem(keys);

        if (certificate is not null)
        {
            builder.ProtectKeysWithCertificate(certificate).UnprotectKeysWithAnyCertificate(certificate);
        }

        return services.BuildServiceProvider().GetDataProtector("Bindery.CirculationAccounts.v1");
    }

    private (X509Certificate2 Certificate, KeyProtectionOptions Options) Certificate()
    {
        using var rsa = RSA.Create(2048);
        var request = new CertificateRequest("CN=bindery-key-protection-test", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        using var made = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(1));

        var options = new KeyProtectionOptions
        {
            CertificatePath = Path.Combine(_root.FullName, "tls.crt"),
            KeyPath = Path.Combine(_root.FullName, "tls.key")
        };

        File.WriteAllText(options.CertificatePath, made.ExportCertificatePem());
        File.WriteAllText(options.KeyPath, rsa.ExportPkcs8PrivateKeyPem());

        return (KeyRingProtection.Load(options)!, options);
    }

    [Fact]
    public void Existing_keys_are_sealed_in_place_and_still_decrypt_what_they_protected()
    {
        var stored = Protector(Keys, certificate: null).Protect("""{"pin":"2468"}""");
        Assert.True(KeyRingProtection.HasUnsealedKeys(Keys));
        Assert.Contains(Keys.EnumerateFiles("*.xml"), file => File.ReadAllText(file.FullName).Contains("<value>"));

        var (certificate, _) = Certificate();
        var sealedCount = KeyRingProtection.SealExistingKeys(Keys, certificate, "Bindery", NullLoggerFactory.Instance);

        Assert.Equal(1, sealedCount);
        Assert.False(KeyRingProtection.HasUnsealedKeys(Keys));
        Assert.All(Keys.EnumerateFiles("*.xml"), file => Assert.DoesNotContain("<value>", File.ReadAllText(file.FullName)));
        Assert.Empty(Keys.EnumerateFiles("*.sealing"));

        // Idempotent: a second start finds nothing left to do.
        Assert.Equal(0, KeyRingProtection.SealExistingKeys(Keys, certificate, "Bindery", NullLoggerFactory.Instance));

        // What the key protected before is readable with the certificate — and only with it.
        Assert.Equal("""{"pin":"2468"}""", Protector(Keys, certificate).Unprotect(stored));
        Assert.ThrowsAny<CryptographicException>(() => Protector(Keys, certificate: null).Unprotect(stored));
    }

    [Fact]
    public void A_key_written_during_a_start_without_the_secret_is_sealed_on_the_next()
    {
        var (certificate, _) = Certificate();
        var first = Protector(Keys, certificate: null).Protect("first");
        KeyRingProtection.SealExistingKeys(Keys, certificate, "Bindery", NullLoggerFactory.Instance);

        // One start without the secret mounted: the sealed key is unreadable, so the framework
        // writes a fresh key — in the clear. The ring now holds one of each.
        var second = Protector(Keys, certificate: null).Protect("second");
        Assert.True(KeyRingProtection.HasUnsealedKeys(Keys));

        Assert.Equal(1, KeyRingProtection.SealExistingKeys(Keys, certificate, "Bindery", NullLoggerFactory.Instance));
        Assert.False(KeyRingProtection.HasUnsealedKeys(Keys));
        Assert.Equal("first", Protector(Keys, certificate).Unprotect(first));
        Assert.Equal("second", Protector(Keys, certificate).Unprotect(second));
    }

    [Fact]
    public void Nothing_to_seal_is_not_an_error()
    {
        var (certificate, _) = Certificate();
        Assert.Equal(0, KeyRingProtection.SealExistingKeys(Keys, certificate, "Bindery", NullLoggerFactory.Instance));
        Assert.False(KeyRingProtection.HasUnsealedKeys(Keys));
    }

    [Fact]
    public void Half_a_configuration_refuses_to_start()
    {
        Assert.Null(KeyRingProtection.Load(new KeyProtectionOptions()));
        Assert.Throws<InvalidOperationException>(() =>
            KeyRingProtection.Load(new KeyProtectionOptions { CertificatePath = "/nowhere/tls.crt" }));
        Assert.Throws<InvalidOperationException>(() =>
            KeyRingProtection.Load(new KeyProtectionOptions { CertificatePath = "/nowhere/tls.crt", KeyPath = "/nowhere/tls.key" }));
    }
}
