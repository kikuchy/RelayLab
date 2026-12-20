#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export IPHONEOS_DEPLOYMENT_TARGET=17.0
for target in aarch64-apple-ios-sim aarch64-apple-ios; do
    cargo build --locked --manifest-path core/Cargo.toml --release --target "$target"
done
xcodegen generate
