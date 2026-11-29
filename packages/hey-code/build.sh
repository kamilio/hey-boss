#!/bin/zsh
set -euo pipefail
package_dir=${0:A:h}
MACOSX_DEPLOYMENT_TARGET=15.0 CARGO_TARGET_DIR="$package_dir/.build/rust" cargo build --locked --release --manifest-path "$package_dir/rust/Cargo.toml" -p hey-code-core
# SwiftPM does not track the Rust archive. Relink products without discarding compiled Swift objects.
for configuration in debug release; do
    rm -f "$package_dir/.build/$configuration/hey-code" \
        "$package_dir/.build/$configuration/hey-codePackageTests.xctest/Contents/MacOS/hey-codePackageTests"
done
swift build --package-path "$package_dir" -c release
