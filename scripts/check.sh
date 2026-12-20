#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cargo fmt --manifest-path core/Cargo.toml --check
cargo clippy --manifest-path core/Cargo.toml --locked --all-targets -- -D warnings
cargo test --manifest-path core/Cargo.toml --locked
python3 tools/test_origin.py
if [ "$(uname -s)" = Darwin ]; then
    ./scripts/generate.sh
    for scheme in RelayLab RelayProbe; do
        xcodebuildmcp simulator test --project-path RelayLab.xcodeproj --scheme "$scheme" \
            --derived-data-path .build/Xcode --simulator-name "${SIMULATOR:-iPhone 17}" \
            --use-latest-os --json '{"extraArgs":["-parallel-testing-enabled","NO"]}'
        xcodebuildmcp device build --project-path RelayLab.xcodeproj --scheme "$scheme" \
            --derived-data-path .build/Xcode --configuration Release --extra-args CODE_SIGNING_ALLOWED=NO
    done
fi
