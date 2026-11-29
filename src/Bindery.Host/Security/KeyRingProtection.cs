using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Xml.Linq;
using Bindery.Host.Configuration;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.AspNetCore.DataProtection.KeyManagement;
using Microsoft.AspNetCore.DataProtection.XmlEncryption;

namespace Bindery.Host.Security;

/// <summary>
/// Seals the data-protection key ring with a certificate held outside the data volume.
/// </summary>
/// <remarks>
/// <para>
/// Every stored secret — library-card numbers and PINs, plugin passwords — is encrypted with
/// ASP.NET Core Data Protection, whose keys live in <c>{DataPath}/keys</c>. Without a key
/// encryptor those keys are written in the clear, on the same volume as the database they
/// protect: anyone with a copy of the volume (a backup, a snapshot, a stolen disk) can decrypt
/// every PIN. With a certificate whose private key lives in a Kubernetes Secret, the volume
/// alone is useless; the secret has to be stolen too.
/// </para>
/// <para>
/// Configuring the certificate only seals keys created from then on, and the key that
/// protects today's PINs would stay readable on disk for as long as it is kept — forever. So
/// on startup <see cref="SealExistingKeys"/> encrypts any key still stored in the clear,
/// in place. The keys themselves do not change, so nothing has to be re-encrypted and nobody
/// re-enters anything. It is careful in the way a one-way change to the only copy of every
/// key has to be: it seals a scratch copy, proves each sealed key decrypts to the same key as
/// the original, and only then replaces each file with an atomic rename.
/// </para>
/// </remarks>
public static class KeyRingProtection
{
    private static readonly XNamespace DataProtection = "http://schemas.asp.net/2015/03/dataProtection";
    private static readonly XName RequiresEncryption = DataProtection + "requiresEncryption";
    private static readonly XName EncryptedSecret = DataProtection + "encryptedSecret";

    /// <summary>The configured certificate, or null when key protection is not configured.</summary>
    /// <exception cref="InvalidOperationException">Half-configured, unreadable, or without a usable private key.</exception>
    public static X509Certificate2? Load(KeyProtectionOptions options)
    {
        if (!options.Enabled)
        {
            return null;
        }

        if (string.IsNullOrWhiteSpace(options.CertificatePath) || string.IsNullOrWhiteSpace(options.KeyPath))
        {
            throw new InvalidOperationException(
                "Bindery:KeyProtection needs both CertificatePath and KeyPath (PEM files, as a Kubernetes TLS secret mounts them).");
        }

        X509Certificate2 certificate;

        try
        {
            certificate = X509Certificate2.CreateFromPemFile(options.CertificatePath, options.KeyPath);
        }
        catch (Exception ex) when (ex is CryptographicException or IOException or UnauthorizedAccessException)
        {
            // Refusing to start is right: starting without it would write new keys in the clear,
            // and keys already sealed with it could not be read at all.
            throw new InvalidOperationException($"Could not load the key-protection certificate: {ex.Message}", ex);
        }

        if (certificate.GetRSAPrivateKey() is null)
        {
            throw new InvalidOperationException("The key-protection certificate must have an RSA key; data protection encrypts keys with RSA.");
        }

        return certificate;
    }

    /// <summary>Whether any key in the directory is sealed — readable only with a certificate.</summary>
    public static bool HasSealedKeys(DirectoryInfo keys) =>
        keys.Exists && keys.EnumerateFiles("*.xml").Any(file => XDocument.Load(file.FullName).Descendants(EncryptedSecret).Any());

    /// <summary>Whether any key in the directory is still stored unencrypted.</summary>
    public static bool HasUnsealedKeys(DirectoryInfo keys) =>
        keys.Exists && keys.EnumerateFiles("*.xml").Any(file => Unsealed(XDocument.Load(file.FullName)).Count > 0);

    /// <summary>
    /// Encrypts every key in <paramref name="keys"/> that is stored in the clear, with the
    /// certificate's public key. Returns how many key files were sealed. Throws, changing
    /// nothing, if a sealed key does not decrypt to exactly the original.
    /// </summary>
    public static int SealExistingKeys(
        DirectoryInfo keys,
        X509Certificate2 certificate,
        string applicationName,
        ILoggerFactory loggerFactory)
    {
        keys.Refresh();

        if (!keys.Exists)
        {
            return 0;
        }

        foreach (var leftover in keys.EnumerateFiles("*.sealing"))
        {
            leftover.Delete();
        }

        var encryptor = new CertificateXmlEncryptor(certificate, loggerFactory);
        var pending = new List<(FileInfo File, XDocument Sealed)>();

        foreach (var file in keys.EnumerateFiles("*.xml"))
        {
            var document = XDocument.Load(file.FullName);
            var unsealed = Unsealed(document);

            if (unsealed.Count == 0)
            {
                continue;
            }

            // Exactly what the framework's own key manager writes for an encrypted key.
            foreach (var element in unsealed)
            {
                var encrypted = encryptor.Encrypt(element);
                element.ReplaceWith(new XElement(
                    EncryptedSecret,
                    new XAttribute("decryptorType", encrypted.DecryptorType.AssemblyQualifiedName!),
                    encrypted.EncryptedElement));
            }

            pending.Add((file, document));
        }

        if (pending.Count == 0)
        {
            return 0;
        }

        Verify(keys, pending, certificate, applicationName);

        foreach (var (file, document) in pending)
        {
            var temporary = Path.Combine(keys.FullName, file.Name + ".sealing");
            document.Save(temporary);
            File.Move(temporary, file.FullName, overwrite: true);
        }

        return pending.Count;
    }

    /// <summary>
    /// Proves the sealed copy is the same key ring: for every key, something encrypted with the
    /// original key decrypts with the sealed one. A sealing bug fails here, before any file on
    /// disk is touched.
    /// </summary>
    private static void Verify(
        DirectoryInfo original,
        IReadOnlyList<(FileInfo File, XDocument Sealed)> pending,
        X509Certificate2 certificate,
        string applicationName)
    {
        var scratch = Directory.CreateTempSubdirectory("bindery-keys-");

        try
        {
            foreach (var file in original.EnumerateFiles("*.xml"))
            {
                file.CopyTo(Path.Combine(scratch.FullName, file.Name));
            }

            foreach (var (file, document) in pending)
            {
                document.Save(Path.Combine(scratch.FullName, file.Name));
            }

            // Both read with the certificate: a ring can already hold sealed keys beside the
            // unsealed ones — say, after one start without the secret mounted, which writes a
            // fresh key in the clear.
            var before = KeyManager(original, applicationName, certificate);
            var after = KeyManager(scratch, applicationName, certificate);

            var sealedKeys = after.GetAllKeys().ToDictionary(key => key.KeyId);
            var payload = RandomNumberGenerator.GetBytes(32);
            var context = "Bindery key sealing check"u8.ToArray();

            foreach (var key in before.GetAllKeys())
            {
                if (!sealedKeys.TryGetValue(key.KeyId, out var sealedKey))
                {
                    throw new InvalidOperationException($"Sealing lost key {key.KeyId:B}; nothing was changed.");
                }

                var cipher = (key.CreateEncryptor() ?? throw Unusable(key.KeyId))
                    .Encrypt(new ArraySegment<byte>(payload), new ArraySegment<byte>(context));
                var plain = (sealedKey.CreateEncryptor() ?? throw Unusable(key.KeyId))
                    .Decrypt(new ArraySegment<byte>(cipher), new ArraySegment<byte>(context));

                if (!plain.AsSpan().SequenceEqual(payload))
                {
                    throw new InvalidOperationException($"Sealed key {key.KeyId:B} does not match the original; nothing was changed.");
                }
            }
        }
        finally
        {
            scratch.Delete(recursive: true);
        }
    }

    private static IKeyManager KeyManager(DirectoryInfo directory, string applicationName, X509Certificate2 certificate)
    {
        var services = new ServiceCollection();
        services.AddLogging();

        // Read-only: no key generation, so checking a ring can never add to it.
        services.AddDataProtection()
            .SetApplicationName(applicationName)
            .PersistKeysToFileSystem(directory)
            .DisableAutomaticKeyGeneration()
            .UnprotectKeysWithAnyCertificate(certificate);

        return services.BuildServiceProvider().GetRequiredService<IKeyManager>();
    }

    private static InvalidOperationException Unusable(Guid id) =>
        new($"Key {id:B} could not be used; nothing was changed.");

    private static List<XElement> Unsealed(XDocument document) =>
        [.. document.Descendants().Where(element => (string?)element.Attribute(RequiresEncryption) == "true")];
}
