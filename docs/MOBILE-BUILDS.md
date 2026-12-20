# Internal mobile builds

`mobile-internal.yml` builds a signed release of the Android and Apple readers whenever main's
copy of `clients/` changes, or on demand from any branch (*Actions → Mobile internal builds →
Run workflow*). Each build is uploaded to the internal app-distribution server over an
ephemeral Tailscale node, and the install links are posted to a private Discord channel.

That server is the builds storefront: sign-in-gated, it lists builds and installs them through
short-lived links. After the uploads the notify job tells it which branch and commit each one is
(`scripts/ci/register-storefront-build.sh`), so they appear under Bindery there.

The repository is public, so its logs are too. Signing runs through `scripts/ci/fastlane-ci.sh`,
which keeps fastlane's output in a private file and prints only a redacted excerpt on failure;
the upload and the Discord post run with their output discarded; the archive never leaves the
runner's temp directory and is never a workflow artifact. `scripts/ci/test-log-isolation.sh`
proves the first of those on every run.

Nothing runs until it is switched on. Both platforms are skipped, not failed, until their
variable is set.

## Setting it up

`scripts/ci/setup-internal-builds.sh` asks for each value below and sets it with `gh`; the
tables say what it is asking for.

Create an environment named `internal-builds` (*Settings → Environments*) and put every secret
below in it, not at repository level. Restricting the environment to `main` stops a manual run
from another branch reaching the secrets; leave it open if you want those.

### Both platforms

| Environment secret | What it is |
| --- | --- |
| `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET` | Tailscale OAuth client that may create ephemeral nodes with the CI tag |
| `TS_TAILNET` | The tailnet's name, held as a secret only so the log redacts it |
| `DISTRIBUTOR_BASE_URL` | The distribution server's address on the tailnet |
| `DISTRIBUTOR_TOKEN` | Its upload token (sent as `X-Auth-Token`) |
| `DISCORD_WEBHOOK_URL` | Optional. Where install links are posted; without it they are only on the server |

Repository variable `TS_TAGS` overrides the node's tags (default `tag:ci`).

### Android

| Environment secret | What it is |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | The signing keystore, base64 |
| `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD` | Its passwords and key alias |

Then set the repository variable `ANDROID_INTERNAL_BUILDS=true`. Keep the keystore: an update
only installs over a build signed with the same key.

### iOS

The .ipa is ad hoc, so it installs only on devices registered with the Apple team. Signing is
fastlane match: the distribution certificate and two ad hoc profiles (`com.unrealjune.bindery` and
`com.unrealjune.bindery.widgets`) live encrypted in a private signing repository, read in CI with a
one-hour token from a GitHub App that can only read that repository.

| Where | Name | What it is |
| --- | --- | --- |
| Environment secret | `MATCH_PASSWORD` | Decrypts the signing repository |
| Environment secret | `SIGNING_APP_PRIVATE_KEY` | The signing GitHub App's private key |
| Repository variable | `SIGNING_APP_CLIENT_ID` | That App's client id |
| Repository variable | `SIGNING_REPOSITORY_OWNER`, `SIGNING_REPOSITORY_NAME` | The signing repository |
| Repository variable | `APPLE_TEAM_ID` | The Apple team |

Create the profiles once, by hand, from a Mac signed in to the team:

```bash
cd clients
APPLE_TEAM_ID=<team> MATCH_GIT_URL=https://github.com/<owner>/<signing-repo>.git bundle exec fastlane ios certs
```

The app uses push notifications, so the `com.unrealjune.bindery` App ID needs the Push
Notifications capability switched on (developer.apple.com → Identifiers) before the profiles
are made; a profile made before that has to be made again — the same command with `force:true`
on the end — or the build fails to sign with the `aps-environment` entitlement. The server's half — an APNs key — is `bindery.push.apns`
in the Helm chart.

Run it again after registering a new device. Then set `IOS_INTERNAL_BUILDS=true`.

## Build numbers

Both builds are numbered by the workflow's run number (`versionCode` on Android,
`CFBundleVersion` on iOS), so each one installs over the last.

## Caches

The rule across this repository's workflows: **main writes caches, everything else reads
them.** A cache written by a pull request lands in that pull request's scope, where no other
run can read it, and only uses up the 10 GB budget.

- Gradle: `setup-gradle` saves only from the default branch. `android.yml` also runs weekly so
  the entries are not evicted for disuse.
- Docker layers: `images.yml` and `ci.yml` write the `type=gha` scopes on main; pull requests
  read them.
- NuGet: restored in `ci.yml` everywhere, saved from main.
- The Apple build has nothing worth caching: no third-party dependencies, and Xcode does not
  reuse build products across fresh checkouts.
