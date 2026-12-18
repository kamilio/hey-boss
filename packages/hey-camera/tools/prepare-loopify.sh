#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -x .build/loopify/rife-ncnn-vulkan ] && [ -f .build/loopify/rife-v4.6/flownet.bin ]; then exit 0; fi
mkdir -p .build
stage=$(mktemp -d "$PWD/.build/loopify.XXXXXX")
trap 'rm -rf "$stage"' EXIT
archive=rife-ncnn-vulkan-20221029-macos
curl -fL "https://github.com/nihui/rife-ncnn-vulkan/releases/download/20221029/$archive.zip" -o "$stage/rife.zip"
(cd "$stage" && echo '4a63a1f3c9c715773c57d2ee51df1b315ed20cd6c63103e45c483ecc4400b595  rife.zip' | shasum -a 256 -c -)
unzip -q "$stage/rife.zip" "$archive/rife-ncnn-vulkan" "$archive/rife-v4.6/*" "$archive/LICENSE" -d "$stage"
mkdir -p .build/loopify
ditto "$stage/$archive" .build/loopify
