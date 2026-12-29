#!/usr/bin/env bash
# Syntax-check all injected scripts, then run the script harnesses (needs Node 18+) and the Mac
# checks of the pure Swift files in parallel.
# background.test.mjs takes ~25 s because it waits out the real timing windows.
set -euo pipefail
cd "$(dirname "$0")/.."

pids=()

if command -v node >/dev/null 2>&1; then
  for f in Onlymusic/Scripts/*.js; do
    node --check "$f"
    echo "syntax ok: $f"
  done
  for suite in adblock:adblock background:background background-races:background music:music player:player ui-cleanup:ui-cleanup; do
    node "scripts/tests/${suite%%:*}.test.mjs" "Onlymusic/Scripts/${suite##*:}.js" &
    pids+=($!)
  done
else
  echo "node not found; skipping script tests" >&2
fi

if command -v swiftc >/dev/null 2>&1; then
  probe_dir="$(mktemp -d)"
  trap 'rm -rf "$probe_dir"' EXIT
  (swiftc Onlymusic/Playback/StreamProbe.swift Onlymusic/Playback/MusicStreamResolver.swift Onlymusic/Playback/PlayIntent.swift \
    Onlymusic/Playback/NativeQueue.swift Onlymusic/Playback/NativeAutoStart.swift \
    Onlymusic/Web/PageCall.swift Onlymusic/Web/NavigationPolicy.swift Onlymusic/Player/PlayerSnapshot.swift Onlymusic/App/TrackAdvanceGuard.swift \
    scripts/tests/swift-checks/*.swift \
    -o "$probe_dir/swift-checks" && "$probe_dir/swift-checks") &
  pids+=($!)
else
  echo "swiftc not found; skipping the Swift checks" >&2
fi

status=0
for pid in ${pids[@]+"${pids[@]}"}; do
  wait "$pid" || status=1
done
exit $status
