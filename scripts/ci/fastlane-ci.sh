#!/usr/bin/env bash

# Run one fastlane lane in CI with its credentials and its output kept off the public log.
#
# Usage: fastlane-ci.sh <environment> <ios|android> <lane> [option:value]...
#
# <environment> only names the GitHub environment the secrets come from, for error messages.
#
# Before fastlane starts, each credential that is present is decoded into a private directory
# under RUNNER_TEMP, everything it decodes to is masked, and the lane is handed only file paths:
#
#   MATCH_GIT_TOKEN                     -> MATCH_GIT_BASIC_AUTHORIZATION (a one-hour GitHub App
#                                          token that can only read the signing repository)
#   ASC_API_KEY_ID, ASC_API_ISSUER_ID,
#   ASC_API_KEY_P8_BASE64               -> ASC_API_KEY_JSON (fastlane's key descriptor)
#   ANDROID_KEYSTORE_BASE64             -> ANDROID_KEYSTORE_PATH
#   PLAY_SERVICE_ACCOUNT_JSON_BASE64    -> PLAY_JSON_KEY_PATH
#
# fastlane's output goes to a file in that directory (it prints parameter tables, and its tools
# print signing identities). On failure only a redacted excerpt is printed. The directory, the
# temporary keychain and fastlane's report are deleted on every exit.
#
# Writes build_seconds=<n> to GITHUB_OUTPUT. FASTLANE_CMD replaces `bundle exec fastlane`
# (scripts/ci/test-log-isolation.sh points it at a stub).

set -euo pipefail
umask 077

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
# The Gemfile and fastlane/ live with the apps they build, not at the root of a .NET repository.
fastlane_root="$repo_root/clients"
# shellcheck source=scripts/ci/ci-common.sh
source "$script_dir/ci-common.sh"

environment="${1:-}"
platform="${2:-}"
lane="${3:-}"
if [[ -z "$environment" || -z "$lane" ]] || [[ "$platform" != ios && "$platform" != android ]]; then
  echo "Usage: fastlane-ci.sh <environment> <ios|android> <lane> [option:value]..." >&2
  exit 2
fi
shift 3

ci_require_runner_temp
workdir="$(mktemp -d "$RUNNER_TEMP/fastlane.XXXXXX")"
cleanup() {
  if [[ "$platform" == ios ]] && command -v security > /dev/null 2>&1; then
    security delete-keychain fastlane_tmp_keychain-db > /dev/null 2>&1 || true
  fi
  rm -f -- "$fastlane_root/fastlane/report.xml"
  if [[ -d "$workdir" ]]; then
    find "$workdir" -depth -delete
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

declare -a lane_env=()

if [[ -n "${MATCH_GIT_TOKEN:-}" ]]; then
  ci_require_env "$environment" MATCH_PASSWORD APPLE_TEAM_ID
  # match sends this as the HTTP Basic credential for the signing repository. Exported so the
  # diagnostic scrubs it too; masked because GitHub only masks the token itself.
  MATCH_GIT_BASIC_AUTHORIZATION="$(printf 'x-access-token:%s' "$MATCH_GIT_TOKEN" | openssl base64 -A)"
  export MATCH_GIT_BASIC_AUTHORIZATION
  ci_mask_value "$MATCH_GIT_BASIC_AUTHORIZATION"
fi

if [[ -n "${ASC_API_KEY_P8_BASE64:-}" ]]; then
  ci_require_env "$environment" ASC_API_KEY_ID ASC_API_ISSUER_ID
  p8="$workdir/asc-api-key.p8"
  ci_decode_secret ASC_API_KEY_P8_BASE64 "$p8"
  if ! grep -q 'BEGIN PRIVATE KEY' "$p8"; then
    echo "ASC_API_KEY_P8_BASE64 did not decode to a PEM private key." >&2
    exit 1
  fi
  # fastlane reads the key from a JSON descriptor rather than argv, which keeps it off the
  # process table. --rawfile preserves the PEM's newlines exactly.
  jq -n --arg key_id "$ASC_API_KEY_ID" --arg issuer_id "$ASC_API_ISSUER_ID" --rawfile key "$p8" \
    '{key_id: $key_id, issuer_id: $issuer_id, key: $key, duration: 1200, in_house: false}' \
    > "$workdir/asc-api-key.json"
  lane_env+=("ASC_API_KEY_JSON=$workdir/asc-api-key.json")
fi

if [[ -n "${ANDROID_KEYSTORE_BASE64:-}" ]]; then
  ci_require_env "$environment" ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD
  ci_decode_secret ANDROID_KEYSTORE_BASE64 "$workdir/upload.keystore"
  lane_env+=("ANDROID_KEYSTORE_PATH=$workdir/upload.keystore")
fi

if [[ -n "${PLAY_SERVICE_ACCOUNT_JSON_BASE64:-}" ]]; then
  play_json="$workdir/play-service-account.json"
  ci_decode_secret PLAY_SERVICE_ACCOUNT_JSON_BASE64 "$play_json"
  if ! jq -e '.private_key | strings' "$play_json" > /dev/null 2>&1; then
    echo "PLAY_SERVICE_ACCOUNT_JSON_BASE64 is not a service account key." >&2
    exit 1
  fi
  # The JSON holds the key on one line with \n escapes; mask the PEM body lines as well.
  jq -r '.private_key' "$play_json" > "$workdir/play-key.pem"
  ci_mask_file_lines "$workdir/play-key.pem"
  rm -f -- "$workdir/play-key.pem"
  lane_env+=("PLAY_JSON_KEY_PATH=$play_json")
fi

read -r -a fastlane_cmd <<< "${FASTLANE_CMD:-bundle exec fastlane}"
log="$workdir/fastlane.log"

start="$(date +%s)"
status=0
(
  cd "$fastlane_root" &&
    ci_run_private "$log" \
      -u MATCH_GIT_TOKEN \
      -u ASC_API_KEY_P8_BASE64 \
      -u ANDROID_KEYSTORE_BASE64 \
      -u PLAY_SERVICE_ACCOUNT_JSON_BASE64 \
      -u DISTRIBUTOR_BASE_URL \
      -u DISTRIBUTOR_TOKEN \
      -u DISCORD_WEBHOOK_URL \
      LANG=en_US.UTF-8 \
      LC_ALL=en_US.UTF-8 \
      FASTLANE_SKIP_UPDATE_CHECK=1 \
      FASTLANE_DISABLE_COLORS=1 \
      FASTLANE_OPT_OUT_USAGE=1 \
      FASTLANE_HIDE_TIMESTAMP=1 \
      FASTLANE_HIDE_CHANGELOG=1 \
      SKIP_SLOW_FASTLANE_WARNING=1 \
      ${lane_env[@]+"${lane_env[@]}"} \
      "${fastlane_cmd[@]}" "$platform" "$lane" "$@"
) || status=$?
seconds="$(($(date +%s) - start))"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'build_seconds=%s\n' "$seconds" >> "$GITHUB_OUTPUT"
fi

if ((status != 0)); then
  echo "fastlane $platform $lane failed after ${seconds}s. Its output was withheld because it prints signing details." >&2
  # The lines that say what broke (compiler, Gradle, fastlane errors), then the tail.
  excerpt="$workdir/excerpt"
  {
    grep -a -E -A2 'error:|What went wrong|FAILURE:|\[!\]|ERROR \[' "$log" || true
    if [[ -n "${GYM_BUILDLOG_PATH:-}" && -d "$GYM_BUILDLOG_PATH" ]]; then
      grep -a -h -E 'error:' "$GYM_BUILDLOG_PATH"/*.log 2> /dev/null || true
    fi
  } | head -n 80 > "$excerpt"
  ci_redacted_diagnostic "$excerpt" 40
  ci_redacted_diagnostic "$log" 12
  exit 1
fi

echo "fastlane $platform $lane finished in ${seconds}s."
