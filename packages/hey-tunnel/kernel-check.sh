#!/bin/sh
set -eu
cd "$(dirname "$0")"
./build.sh
export TMPDIR="$PWD/target/tmp"
architecture=$(docker info --format '{{.Architecture}}')
case "$architecture" in
  aarch64|arm64) architecture=arm64 ;;
  x86_64|amd64) architecture=amd64 ;;
  *) echo "Unsupported Docker architecture: $architecture" >&2; exit 1 ;;
esac
CGO_ENABLED=0 GOOS=linux GOARCH="$architecture" go -C tests/peer build -o ../../target/kernel-backend .
docker build -f tests/kernel/Dockerfile -t hey-tunnel-kernel-test .
node tests/browser.mjs --kernel
