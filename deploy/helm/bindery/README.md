# Bindery Helm chart

The chart installs the Bindery host and renders the plugin registry it reads at boot.
Plugins are containers that speak HTTP. Sidecars are reached on localhost; service-mode
plugins get their own Deployment and Service. Neither shape shares `/data` or `/library`
with Bindery.

```yaml
plugins:
  - name: fanficfare
    enabled: true
    mode: sidecar                 # sidecar | service
    image: ghcr.io/OWNER/bindery-plugin-fanficfare:0.1.0
    port: 8080
    resources: { limits: { memory: 512Mi } }
    configSecret: fanficfare-creds
```

## Admins and members

Everyone who signs in has a private shelf; admins also manage plugins, shared plugin
settings, and rescans. Name them by an OIDC claim:

```yaml
bindery:
  auth:
    scopes: ["openid", "profile", "email", "groups"]   # if your provider needs a scope for it
    adminClaim: groups
    adminValues: ["bindery-admins"]
```

Leave `adminValues` empty and the first person who ever signed in is the admin. Groups are
read at sign-in, so removing someone from the admin group applies when they next sign in.

Secrets stay in Kubernetes Secrets, not in values. Set `bindery.plugins.tokenSecret.existingSecret`
for the shared host-to-plugin bearer token and `bindery.oidc.clientSecret.existingSecret`
for the OIDC client secret. If no plugin token Secret is supplied, the chart creates one.

### Sealing the key ring

Stored library-card PINs and plugin passwords are encrypted with keys that live on the data
volume — in the clear, next to the database, unless you give Bindery a certificate to seal
them with. Create any self-signed RSA certificate as a TLS Secret and point the chart at it:

```bash
openssl req -x509 -newkey rsa:3072 -nodes -days 36500 -subj /CN=bindery-key-protection \
  -keyout tls.key -out tls.crt
kubectl -n bindery create secret tls bindery-key-protection --cert tls.crt --key tls.key
```

```yaml
bindery:
  keyProtection:
    existingSecret: bindery-key-protection
```

On the next start Bindery seals every existing key in place (it checks each one decrypts to
the same key first, and changes nothing otherwise), and seals every new key from then on.
Nothing needs re-entering. **Keep a copy of `tls.key` somewhere safe**: once keys are sealed,
losing it makes every stored secret unrecoverable. Backups or snapshots of the volume taken
before sealing still hold the old, unsealed keys.
