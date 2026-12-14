#!/usr/bin/env bash

# Post one message with the internal builds' install links to a Discord webhook.
#
# This repository is public, so nothing here prints: the install URLs and the webhook only ever
# go to Discord, and the caller suppresses this script's output as well.
#
# Required env: DISCORD_WEBHOOK_URL
# Optional env: IOS_RESULT, IOS_URL, ANDROID_RESULT, ANDROID_URL, COMMIT_SHA, COMMIT_URL, REF_NAME

set -euo pipefail
umask 077

: "${DISCORD_WEBHOOK_URL:?DISCORD_WEBHOOK_URL must be set}"

line() {
  local name="$1" result="${2:-skipped}" url="${3:-}"
  case "$result" in
    success) [[ -n "$url" ]] && printf '**%s:** [install](%s)\n' "$name" "$url" || printf '**%s:** built, no link\n' "$name" ;;
    skipped) ;;
    *) printf '**%s:** build failed\n' "$name" ;;
  esac
}

content="$(
  printf '📚 **Bindery** internal build'
  [[ -n "${REF_NAME:-}" ]] && printf ' · `%s`' "$REF_NAME"
  if [[ -n "${COMMIT_SHA:-}" ]]; then
    if [[ -n "${COMMIT_URL:-}" ]]; then printf ' · [%s](<%s>)' "${COMMIT_SHA:0:7}" "$COMMIT_URL"; else printf ' · %s' "${COMMIT_SHA:0:7}"; fi
  fi
  printf '\n'
  line iOS "${IOS_RESULT:-}" "${IOS_URL:-}"
  line Android "${ANDROID_RESULT:-}" "${ANDROID_URL:-}"
)"

jq -n --arg content "$content" '{content: $content, allowed_mentions: {parse: []}}' |
  curl --fail --silent --show-error --max-time 30 \
    --header 'Content-Type: application/json' --data-binary @- \
    "$DISCORD_WEBHOOK_URL" > /dev/null 2>&1
