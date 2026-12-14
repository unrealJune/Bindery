#!/usr/bin/env bash
# shellcheck shell=bash

# Shared plumbing for the CI build and submit wrappers. Source this file; do not execute it.
#
# This repository is public, so its Actions logs are too. Tools that handle signing material
# print more than they should: fastlane prints its parameter tables, gym's and Gradle's logs name
# keystores and identities, and a failing tool can dump its whole environment. The rules, ported
# from crypt-o-graphic/streetCryptid's eas-ci-common.sh:
#
#   - Every credential tool runs through `ci_run_private`, which strips the GitHub Actions
#     command files and debug switches from its environment and sends all of its output to a
#     mode-600 file under RUNNER_TEMP. Nothing it prints reaches the log directly.
#   - A failure surfaces only `ci_redacted_diagnostic`: the tail of that file, with key material,
#     long base64 runs, query-string values and every known secret value replaced.
#   - Anything derived from a secret (a decoded key, a PEM body) is registered with the runner's
#     log scrubber before any tool runs, because GitHub masks only the secret's exact value.
#
# scripts/ci/test-log-isolation.sh proves these properties against a stub that prints everything.

# The environment variables that hold credentials. ci_redacted_diagnostic scrubs their values,
# however short, from anything it prints.
CI_SECRET_VARS=(
  MATCH_PASSWORD
  MATCH_GIT_TOKEN
  MATCH_GIT_BASIC_AUTHORIZATION
  ASC_API_KEY_ID
  ASC_API_ISSUER_ID
  ASC_API_KEY_P8_BASE64
  ANDROID_KEYSTORE_BASE64
  ANDROID_KEYSTORE_PASSWORD
  ANDROID_KEY_PASSWORD
  PLAY_SERVICE_ACCOUNT_JSON_BASE64
  DISTRIBUTOR_BASE_URL
  DISTRIBUTOR_TOKEN
  DISCORD_WEBHOOK_URL
)

ci_require_runner_temp() {
  : "${RUNNER_TEMP:?RUNNER_TEMP must be set}"
}

# App archives never leave RUNNER_TEMP: they are not cached, not uploaded as workflow artifacts,
# and the job's always-cleanup step deletes them.
ci_require_temp_path() {
  ci_require_runner_temp
  case "$1" in
    "$RUNNER_TEMP"/*) ;;
    *)
      echo "$2 must be inside RUNNER_TEMP." >&2
      exit 2
      ;;
  esac
}

ci_require_env() {
  local environment="$1" name
  shift
  local -a missing=()
  for name in "$@"; do
    if [[ -z "${!name:-}" ]]; then
      missing+=("$name")
    fi
  done
  if ((${#missing[@]})); then
    printf 'The %s environment is missing: %s\n' "$environment" "${missing[*]}" >&2
    exit 1
  fi
}

# Register a value with the runner's log scrubber. Values under 16 characters are skipped: masking
# a short common substring would blank out unrelated log text. Short secrets are still scrubbed
# from diagnostics by value (CI_SECRET_VARS).
ci_mask_value() {
  local value="$1"
  [[ -n "${GITHUB_ACTIONS:-}" ]] || return 0
  ((${#value} >= 16)) || return 0
  printf '::add-mask::%s\n' "$value"
}

# ::add-mask:: is line-oriented, so a multi-line credential is registered a line at a time. That
# also covers the single-line JSON form of the same key: the scrubber matches substrings.
ci_mask_file_lines() {
  local file="$1" line
  [[ -n "${GITHUB_ACTIONS:-}" ]] || return 0
  [[ -s "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      -----BEGIN* | -----END* | '') continue ;;
    esac
    ci_mask_value "$line"
  done < "$file"
}

# Decode a base64 secret into a mode-600 file and mask what it decodes to.
ci_decode_secret() {
  local name="$1" out="$2"
  if ! tr -d '\r\n' <<< "${!name}" | openssl base64 -d -A > "$out" 2> /dev/null || [[ ! -s "$out" ]]; then
    echo "$name is not valid base64." >&2
    exit 1
  fi
  chmod 600 "$out"
  # Only text (PEM, JSON) is registered line by line. A binary secret (the keystore) is never
  # printed, GitHub already masks its base64 form, and its bytes in an ::add-mask:: command could
  # break the command and echo part of it.
  if ! LC_ALL=C grep -aq '[^[:print:][:space:]]' "$out"; then
    ci_mask_file_lines "$out"
  fi
}

# Run a credential-handling tool with all of its output in <log>. Strips what would let it write
# into the job (outputs, env, path, summary) or turn on debug output.
ci_run_private() {
  local log="$1"
  shift
  env \
    -u DEBUG \
    -u FASTLANE_VERBOSE \
    -u GITHUB_ENV \
    -u GITHUB_PATH \
    -u GITHUB_STATE \
    -u GITHUB_STEP_SUMMARY \
    -u GITHUB_OUTPUT \
    -u RUNNER_DEBUG \
    -u ACTIONS_STEP_DEBUG \
    "$@" > "$log" 2>&1
}

# Print just enough of a failed tool's output to act on. Key material, long base64-ish runs (keys,
# tokens, JWTs), query-string values and the value of every CI_SECRET_VARS entry are replaced, and
# only the tail is kept so a stack trace cannot push the redaction budget aside. Lines holding
# binary bytes (a dumped keystore) are dropped whole. The full output
# stays in the file, under RUNNER_TEMP, which the caller deletes.
ci_redacted_diagnostic() {
  local file="$1" limit="${2:-12}"
  [[ -s "$file" ]] || return 0
  local name
  local -a secrets=()
  for name in "${CI_SECRET_VARS[@]}"; do
    if [[ -n "${!name:-}" ]]; then
      secrets+=("${!name}")
    fi
  done
  echo "Diagnostic (redacted):" >&2
  # Secret values go through the environment, never argv, one per line (a multi-line secret is
  # scrubbed line by line), longest first so a value inside another cannot leave a fragment.
  CI_REDACT_VALUES="$(printf '%s\n' ${secrets[@]+"${secrets[@]}"})" perl -0777 -pe '
    BEGIN {
      my %seen;
      @values = sort { length($b) <=> length($a) }
        grep { length && !$seen{$_}++ } map { s/\r//gr } split /\n/, ($ENV{CI_REDACT_VALUES} // "");
    }
    for my $value (@values) { s/\Q$value\E/[redacted]/g }
    s/-----BEGIN [A-Z ]+-----.*?(-----END [A-Z ]+-----|\z)/[redacted key material]/gs;
    s#[A-Za-z0-9+/_=-]{40,}#[redacted]#g;
    s#([?&])([A-Za-z_]+)=[^\s&]+#$1$2=[redacted]#g;
    s#(password|passphrase|secret|token)(["\x27]?\s*[:=]\s*)\S+#${1}${2}[redacted]#gi;
  ' "$file" |
    LC_ALL=C grep -a -v -e '^[[:space:]]*$' -e '[^[:print:][:space:]]' |
    tail -n "$limit" |
    cut -c 1-300 |
    sed 's/^/  /' >&2
}
