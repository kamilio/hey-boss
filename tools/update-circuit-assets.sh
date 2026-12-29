#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
runtime="$(cd "$1" && pwd)"
tools/web-assets/node_modules/.bin/esbuild tools/web-assets/circuits.mjs --bundle --minify --format=iife --target=safari16,chrome100 --alias:circuit-runtime="$runtime/dist/browser.js" --outfile=assets/circuit-preview/circuits.js
cp "$runtime/LICENSE" assets/circuit-preview/LICENSE
