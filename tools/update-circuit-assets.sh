#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
runtime="$(cd "$1" && pwd)"
tools/web-assets/node_modules/.bin/esbuild tools/web-assets/circuits.mjs --bundle --minify --supported:template-literal=false --format=iife --target=safari16,chrome100 --alias:circuit-runtime="$runtime/src/browser.ts" --alias:safe-bash-circuit-engine="$runtime/../safe-bash-circuit-engine/src/index.ts" --alias:gallery-ink="$runtime/../diagram-style/src/gallery-ink.ts" --alias:diagram-style="$runtime/../diagram-style/src/index.ts" --outfile=assets/circuit-preview/circuits.js
cp "$runtime/LICENSE" assets/circuit-preview/LICENSE
