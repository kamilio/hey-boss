#!/bin/zsh
set -euo pipefail
package_dir=${0:A:h}
MACOSX_DEPLOYMENT_TARGET=15.0 CARGO_TARGET_DIR="$package_dir/.build/rust" cargo build --locked --release --manifest-path "$package_dir/rust/Cargo.toml" -p hey-code-core
# SwiftPM does not track the Rust archive; invalidate its bridge module before linking.
touch "$package_dir/Sources/HeyCodeCore/module.modulemap"
swift build --package-path "$package_dir"
