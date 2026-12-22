#!/usr/bin/env bash
# Syntax-check all injected scripts and run the script harnesses (needs Node 18+).
# background.test.mjs takes ~10 s because it waits out the real 3 s timing windows.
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

node scripts/tests/adblock.test.mjs Onlymusic/Scripts/adblock.js
node scripts/tests/background.test.mjs Onlymusic/Scripts/background.js
node scripts/tests/music.test.mjs Onlymusic/Scripts/music.js
node scripts/tests/ui-cleanup.test.mjs Onlymusic/Scripts/ui-cleanup.js
