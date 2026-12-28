#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="$PWD/rust/target"
export IPHONEOS_DEPLOYMENT_TARGET=18.0
toolchain="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/bin"
export CC="$toolchain/clang"
export AR="$toolchain/ar"
export PATH="$toolchain:$PATH"
case "${PLATFORM_NAME:-iphonesimulator}" in
  iphoneos) target=aarch64-apple-ios ;;
  iphonesimulator) target=aarch64-apple-ios-sim ;;
  *) echo 'Build with the iOS device or Apple silicon simulator SDK.' >&2; exit 1 ;;
esac
# Pass Xcode's SDK through to cc; nested xcrun calls can wait on its build service.
if [[ -z "${SDKROOT:-}" ]]; then
  export SDKROOT="$(xcrun --sdk "${PLATFORM_NAME:-iphonesimulator}" --show-sdk-path)"
fi
cargo build --manifest-path rust/Cargo.toml --locked --release --target "$target"
