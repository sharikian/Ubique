#!/usr/bin/env bash
set -euo pipefail

build_log="$RUNNER_TEMP/android-build.log"
retry_delay=60

for attempt in 1 2 3 4; do
  if flutter build apk --no-pub --dart-define-from-file=control-client.json -Pdisable-abi-filtering=true "$@" 2>&1 | tee "$build_log"; then
    exit 0
  fi
  if [[ "$attempt" -eq 4 ]] || ! grep -qiE 'status code 429|Too Many Requests' "$build_log"; then
    exit 1
  fi
  echo "Maven or Gradle returned HTTP 429. Retrying in ${retry_delay}s."
  sleep "$retry_delay"
  retry_delay=$((retry_delay * 2))
done
