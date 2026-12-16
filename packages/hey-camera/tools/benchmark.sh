#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .checks
binary=$(mktemp "$PWD/.checks/benchmark.XXXXXX")
trap 'rm -f "$binary"' EXIT
swiftc -O Sources/CameraCore/*.swift tools/benchmark.swift -o "$binary"
"$binary" "$@"
