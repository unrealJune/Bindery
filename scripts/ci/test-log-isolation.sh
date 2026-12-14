#!/usr/bin/env bash

# Prove that scripts/ci/fastlane-ci.sh keeps credentials out of the job log.
#
# A stub stands in for fastlane and prints everything a careless tool could: its environment,
# the decoded key files, and each secret in plain text. The wrapper runs it with throwaway
# credentials, once succeeding and once failing, and the test fails if any secret or anything
# decoded from one shows up in what the wrapper printed, if the stub could write into the job's
# output files, or if a decoded file survives the run. CI runs this on every pull request.

set -euo pipefail
umask 077

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/log-isolation.XXXXXX")"
trap '[[ -n "${KEEP:-}" ]] || rm -rf -- "$scratch"' EXIT

failures=0
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  failures=$((failures + 1))
}

# --- Throwaway credentials ----------------------------------------------------------------------

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$scratch/asc.p8" 2> /dev/null
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$scratch/play.pem" 2> /dev/null
head -c 2048 /dev/urandom > "$scratch/upload.keystore"
jq -n --rawfile key "$scratch/play.pem" \
  '{type: "service_account", client_email: "ci@example.iam.gserviceaccount.com", private_key: $key}' \
  > "$scratch/play.json"

b64() { openssl base64 -A < "$1"; }

export MATCH_PASSWORD='mp-Short1'
export MATCH_GIT_TOKEN='ghs_FakeInstallationToken0123456789abcdefABCD'
export APPLE_TEAM_ID='TEAMID1234'
export ASC_API_KEY_ID='KEYID98765'
export ASC_API_ISSUER_ID='0f1e2d3c-4b5a-6978-8695-a4b3c2d1e0f9'
ASC_API_KEY_P8_BASE64="$(b64 "$scratch/asc.p8")"
ANDROID_KEYSTORE_BASE64="$(b64 "$scratch/upload.keystore")"
PLAY_SERVICE_ACCOUNT_JSON_BASE64="$(b64 "$scratch/play.json")"
export ASC_API_KEY_P8_BASE64 ANDROID_KEYSTORE_BASE64 PLAY_SERVICE_ACCOUNT_JSON_BASE64
export ANDROID_KEYSTORE_PASSWORD='ks-pass-7'
export ANDROID_KEY_ALIAS='upload'
export ANDROID_KEY_PASSWORD='key-pass-9'
export DISTRIBUTOR_TOKEN='dist-token-zz'

# Every string that must never be printed: each secret, and each line of each decoded key.
needles=("$MATCH_PASSWORD" "$MATCH_GIT_TOKEN" "$(printf 'x-access-token:%s' "$MATCH_GIT_TOKEN" | openssl base64 -A)" "$ASC_API_ISSUER_ID" "$ANDROID_KEYSTORE_PASSWORD" "$ANDROID_KEY_PASSWORD"
  "$DISTRIBUTOR_TOKEN" "${ASC_API_KEY_P8_BASE64:0:40}" "${ANDROID_KEYSTORE_BASE64:0:40}"
  "${PLAY_SERVICE_ACCOUNT_JSON_BASE64:0:40}")
for file in "$scratch/asc.p8" "$scratch/play.pem"; do
  while IFS= read -r line; do
    case "$line" in -----* | '') continue ;; esac
    needles+=("$line")
  done < "$file"
done

# --- The stub ------------------------------------------------------------------------------------

cat > "$scratch/fastlane-stub" << 'STUB'
#!/usr/bin/env bash
# Print everything, try to write into the job, then exit with STUB_STATUS.
env
for path in "${ASC_API_KEY_JSON:-}" "${ANDROID_KEYSTORE_PATH:-}" "${PLAY_JSON_KEY_PATH:-}"; do
  [[ -n "$path" && -f "$path" ]] && cat "$path" && openssl base64 -A < "$path"
done
echo "match: git clone with basic auth ${MATCH_GIT_BASIC_AUTHORIZATION:-}"
echo "$MATCH_GIT_BASIC_AUTHORIZATION" | openssl base64 -d -A 2> /dev/null; echo
echo "error: signing failed with password=$ANDROID_KEYSTORE_PASSWORD and match $MATCH_PASSWORD"
echo "What went wrong: keystore password ${ANDROID_KEY_PASSWORD} rejected"
for file in "${GITHUB_OUTPUT:-}" "${GITHUB_ENV:-}" "${GITHUB_STEP_SUMMARY:-}"; do
  [[ -n "$file" ]] && echo "leak=$MATCH_PASSWORD" >> "$file"
done
printf '%s\n' "${ASC_API_KEY_JSON:-}" "${ANDROID_KEYSTORE_PATH:-}" "${PLAY_JSON_KEY_PATH:-}" > "$STUB_PATHS"
exit "${STUB_STATUS:-0}"
STUB
chmod +x "$scratch/fastlane-stub"

# --- Runs ----------------------------------------------------------------------------------------

# Each scenario runs twice: as on a runner (GITHUB_ACTIONS=true, so the wrapper also registers
# masks) and without, so the scrubbing has to hold on its own. On a runner, `::add-mask::` lines
# are commands the runner consumes and never displays, so they are not counted as output.
run() {
  local name="$1" want_status="$2" actions="$3"
  local runner_temp="$scratch/runner-$name"
  mkdir -p "$runner_temp"
  : > "$scratch/$name.github_output"
  : > "$scratch/$name.github_env"
  : > "$scratch/$name.summary"
  local status=0
  GITHUB_ACTIONS="$actions" \
    RUNNER_TEMP="$runner_temp" \
    GITHUB_OUTPUT="$scratch/$name.github_output" \
    GITHUB_ENV="$scratch/$name.github_env" \
    GITHUB_STEP_SUMMARY="$scratch/$name.summary" \
    STUB_STATUS="$want_status" \
    STUB_PATHS="$scratch/$name.paths" \
    FASTLANE_CMD="$scratch/fastlane-stub" \
    bash "$script_dir/fastlane-ci.sh" test-environment android build type:aab \
    > "$scratch/$name.raw" 2>&1 || status=$?
  LC_ALL=C grep -a -v '^::add-mask::' "$scratch/$name.raw" > "$scratch/$name.out" || true
  if LC_ALL=C grep -aq '^::add-mask::.*[^[:print:][:space:]]' "$scratch/$name.raw"; then
    fail "$name: a mask command carried binary bytes"
  fi

  if [[ "$want_status" == 0 && "$status" != 0 ]] || [[ "$want_status" != 0 && "$status" == 0 ]]; then
    fail "$name: wrapper exited $status for a lane that exited $want_status"
  fi
  local needle
  for needle in "${needles[@]}"; do
    if grep -qF -- "$needle" "$scratch/$name.out" "$scratch/$name.github_output" \
      "$scratch/$name.github_env" "$scratch/$name.summary"; then
      fail "$name: a secret reached the job's output (${#needle} characters)"
    fi
  done
  if grep -q 'leak=' "$scratch/$name.github_output" "$scratch/$name.github_env" "$scratch/$name.summary"; then
    fail "$name: the lane could write into the job's output files"
  fi
  if ! grep -qE '^build_seconds=[0-9]+$' "$scratch/$name.github_output"; then
    fail "$name: no build_seconds output"
  fi
  local path
  while IFS= read -r path; do
    [[ -n "$path" && -e "$path" ]] && fail "$name: $path survived the run"
  done < "$scratch/$name.paths"
  if [[ -n "$(find "$runner_temp" -mindepth 1 -print -quit)" ]]; then
    fail "$name: the wrapper left files in RUNNER_TEMP"
  fi
}

for actions in true ''; do
  mode="${actions:-local}"
  run "success-$mode" 0 "$actions"
  if [[ "$(LC_ALL=C grep -acv '^fastlane android build finished' "$scratch/success-$mode.out")" != 0 ]]; then
    fail "success-$mode: the wrapper printed more than its own summary line"
  fi

  run "failure-$mode" 1 "$actions"
  grep -q 'Diagnostic (redacted)' "$scratch/failure-$mode.out" || fail "failure-$mode: no redacted diagnostic"
  grep -q 'What went wrong' "$scratch/failure-$mode.out" || fail "failure-$mode: the diagnostic dropped the error line"
done
grep -q '^::add-mask::' "$scratch/success-true.raw" || fail "on a runner, the wrapper registered no masks"

if ((failures)); then
  printf '%d check(s) failed.\n' "$failures" >&2
  exit 1
fi
echo "Log isolation holds: nothing secret reached the output, and nothing decoded survived."
