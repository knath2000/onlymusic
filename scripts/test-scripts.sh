#!/usr/bin/env bash
# Syntax-check all injected scripts and run the script harnesses in parallel (needs Node 18+).
# background.test.mjs takes ~25 s because it waits out the real timing windows.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v node >/dev/null 2>&1; then
  echo "node not found; skipping script tests" >&2
  exit 0
fi

for f in Onlymusic/Scripts/*.js; do
  node --check "$f"
  echo "syntax ok: $f"
done

pids=()
for suite in adblock:adblock background:background background-races:background music:music ui-cleanup:ui-cleanup; do
  node "scripts/tests/${suite%%:*}.test.mjs" "Onlymusic/Scripts/${suite##*:}.js" &
  pids+=($!)
done

if command -v swiftc >/dev/null 2>&1; then
  probe_dir="$(mktemp -d)"
  trap 'rm -rf "$probe_dir"' EXIT
  (swiftc Onlymusic/Playback/StreamProbe.swift Onlymusic/Playback/NativeButton.swift scripts/tests/stream-probe/main.swift \
    -o "$probe_dir/stream-probe" && "$probe_dir/stream-probe") &
  pids+=($!)
else
  echo "swiftc not found; skipping stream-probe" >&2
fi

status=0
for pid in "${pids[@]}"; do
  wait "$pid" || status=1
done
exit $status
