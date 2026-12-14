#!/usr/bin/env bash

# Sets up everything the "Mobile internal builds" workflow needs on GitHub, by asking for it:
# the internal-builds environment, its secrets, and the repository variables. Run it by hand,
# once, from a machine where `gh` is signed in with admin access to the repository.
#
#   scripts/ci/setup-internal-builds.sh [owner/repo]
#
# Press Return at any prompt to leave that value as it is on GitHub. Secret values are read
# without echo and handed to `gh` on stdin, so they are never in the process table, the shell
# history or this script's output. See docs/MOBILE-BUILDS.md for what each one is.

set -euo pipefail
umask 077

ENVIRONMENT=internal-builds

command -v gh > /dev/null || { echo "This needs the GitHub CLI (gh)." >&2; exit 1; }
repo="${1:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"

echo "Repository:  $repo"
echo "Environment: $ENVIRONMENT"
echo "Press Return at any prompt to skip it."
echo

set_count=0

# ask_secret NAME "what it is"
ask_secret() {
  local name="$1" what="$2" value
  printf '%s — %s\n  value (hidden): ' "$name" "$what"
  IFS= read -r -s value || true
  echo
  if [[ -z "$value" ]]; then
    echo "  skipped"
    return 0
  fi
  printf '%s' "$value" | gh secret set "$name" --repo "$repo" --env "$ENVIRONMENT" > /dev/null
  echo "  set"
  set_count=$((set_count + 1))
}

# ask_secret_file NAME "what it is": for values that span lines, such as a PEM key.
ask_secret_file() {
  local name="$1" what="$2" path
  printf '%s — %s\n  path to the file: ' "$name" "$what"
  IFS= read -r path || true
  path="${path/#\~/$HOME}"
  if [[ -z "$path" ]]; then
    echo "  skipped"
    return 0
  fi
  if [[ ! -f "$path" ]]; then
    echo "  no such file, skipped"
    return 0
  fi
  gh secret set "$name" --repo "$repo" --env "$ENVIRONMENT" < "$path" > /dev/null
  echo "  set"
  set_count=$((set_count + 1))
}

# ask_variable NAME "what it is" [default]
ask_variable() {
  local name="$1" what="$2" default="${3:-}" value
  if [[ -n "$default" ]]; then
    printf '%s — %s\n  value [%s]: ' "$name" "$what" "$default"
  else
    printf '%s — %s\n  value: ' "$name" "$what"
  fi
  IFS= read -r value || true
  value="${value:-$default}"
  if [[ -z "$value" ]]; then
    echo "  skipped"
    return 0
  fi
  gh variable set "$name" --repo "$repo" --body "$value" > /dev/null
  echo "  set to $value"
}

yes_no() {
  local answer
  printf '%s [y/N]: ' "$1"
  IFS= read -r answer || true
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]]
}

# macOS ships a keytool stub that only says no Java is installed, so look for one that runs.
find_keytool() {
  local candidate
  for candidate in keytool "${JAVA_HOME:-/nonexistent}/bin/keytool" \
    "$HOME"/.local/share/mise/installs/java/*/bin/keytool \
    "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/keytool" \
    /opt/homebrew/opt/openjdk*/bin/keytool; do
    if "$candidate" -help > /dev/null 2>&1; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

echo "== Environment =="
gh api --method PUT "repos/$repo/environments/$ENVIRONMENT" > /dev/null
echo "$ENVIRONMENT exists."
echo

echo "== Tailscale and the distribution server =="
ask_secret TS_OAUTH_CLIENT_ID "Tailscale OAuth client id"
ask_secret TS_OAUTH_SECRET "Tailscale OAuth client secret"
ask_secret TS_TAILNET "the tailnet's name (a secret only so logs redact it)"
ask_secret DISTRIBUTOR_BASE_URL "the distribution server's address on the tailnet"
ask_secret DISTRIBUTOR_TOKEN "its upload token"
ask_secret DISCORD_WEBHOOK_URL "optional: webhook the install links are posted to"
ask_variable TS_TAGS "optional: tags for the CI node, comma-separated (default tag:ci)"
echo

echo "== iOS signing =="
ask_secret MATCH_PASSWORD "decrypts the signing repository"
ask_secret_file SIGNING_APP_PRIVATE_KEY "the signing GitHub App's private key (.pem)"
ask_variable SIGNING_APP_CLIENT_ID "the signing GitHub App's client id"
ask_variable SIGNING_REPOSITORY_OWNER "owner of the signing repository" crypt-o-graphic
ask_variable SIGNING_REPOSITORY_NAME "name of the signing repository" signing
ask_variable APPLE_TEAM_ID "the Apple team" X37464B5A7
echo

echo "== Android signing =="
keystore=""
if yes_no "Generate a new keystore for Bindery? (No if you already have one)"; then
  keytool_bin="$(find_keytool)" || {
    echo "  No working JDK found, so no keystore can be generated here. Install one (or run this" >&2
    echo "  script as: mise x java -- $0) and run it again; everything already set is kept." >&2
    exit 1
  }
  printf '  where to keep it [%s]: ' "$HOME/bindery-internal.keystore"
  IFS= read -r keystore || true
  keystore="${keystore:-$HOME/bindery-internal.keystore}"
  keystore="${keystore/#\~/$HOME}"
  if [[ -e "$keystore" ]]; then
    echo "  $keystore already exists; not overwriting it." >&2
    exit 1
  fi
  printf '  a password for it, 6+ characters (hidden): '
  IFS= read -r -s store_pass || true
  echo
  [[ ${#store_pass} -ge 6 ]] || { echo "  too short." >&2; exit 1; }
  # The password goes in through the environment, not the command line.
  BINDERY_STORE_PASS="$store_pass" "$keytool_bin" -genkeypair -keystore "$keystore" -storetype PKCS12 \
    -alias bindery -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=Bindery" \
    -storepass:env BINDERY_STORE_PASS -keypass:env BINDERY_STORE_PASS > /dev/null
  echo "  wrote $keystore — keep it and its password: updates only install over builds signed with it."
  base64 < "$keystore" | tr -d '\n' | gh secret set ANDROID_KEYSTORE_BASE64 --repo "$repo" --env "$ENVIRONMENT" > /dev/null
  printf '%s' "$store_pass" | gh secret set ANDROID_KEYSTORE_PASSWORD --repo "$repo" --env "$ENVIRONMENT" > /dev/null
  printf '%s' "$store_pass" | gh secret set ANDROID_KEY_PASSWORD --repo "$repo" --env "$ENVIRONMENT" > /dev/null
  printf 'bindery' | gh secret set ANDROID_KEY_ALIAS --repo "$repo" --env "$ENVIRONMENT" > /dev/null
  unset store_pass
  echo "  set ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, ANDROID_KEY_PASSWORD"
  set_count=$((set_count + 4))
else
  printf 'ANDROID_KEYSTORE_BASE64 — the signing keystore\n  path to the keystore file: '
  IFS= read -r keystore || true
  keystore="${keystore/#\~/$HOME}"
  if [[ -n "$keystore" && -f "$keystore" ]]; then
    base64 < "$keystore" | tr -d '\n' | gh secret set ANDROID_KEYSTORE_BASE64 --repo "$repo" --env "$ENVIRONMENT" > /dev/null
    echo "  set"
    set_count=$((set_count + 1))
  else
    echo "  skipped"
  fi
  ask_secret ANDROID_KEYSTORE_PASSWORD "the keystore's password"
  ask_secret ANDROID_KEY_ALIAS "the key's alias"
  ask_secret ANDROID_KEY_PASSWORD "the key's password"
fi
echo

echo "== Switch the builds on =="
if yes_no "Build iOS? (IOS_INTERNAL_BUILDS=true)"; then
  gh variable set IOS_INTERNAL_BUILDS --repo "$repo" --body true > /dev/null
  echo "  on"
fi
if yes_no "Build Android? (ANDROID_INTERNAL_BUILDS=true)"; then
  gh variable set ANDROID_INTERNAL_BUILDS --repo "$repo" --body true > /dev/null
  echo "  on"
fi
echo

echo "Done: $set_count secret(s) set this run. What $ENVIRONMENT holds now:"
gh secret list --repo "$repo" --env "$ENVIRONMENT" | awk '{print "  " $1}'
echo "Repository variables:"
gh variable list --repo "$repo" | awk '{print "  " $1 "=" $2}'
