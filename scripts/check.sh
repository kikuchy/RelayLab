#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ ! -x .venv/bin/python ]; then
    python3 -c 'import sys; sys.version_info >= (3, 10) or sys.exit("Python 3.10以降が必要です。python3 のバージョンを確認してください。")'
    python3 -m venv .venv
fi
.venv/bin/python -m pip install --require-virtualenv --disable-pip-version-check -q -r tools/requirements.txt

cargo fmt --manifest-path core/Cargo.toml --check
cargo clippy --manifest-path core/Cargo.toml --locked --all-targets -- -D warnings
cargo test --manifest-path core/Cargo.toml --locked
.venv/bin/python tools/test_origin.py
if [ "$(uname -s)" = Darwin ]; then
    ./scripts/generate.sh
    for scheme in RelayLab RelayLabE1 RelayProbe; do
        if [ "$scheme" = RelayLabE1 ]; then
            ./scripts/e1-origin.sh 127.0.0.1 &
            origin_pid=$!
            trap 'kill "$origin_pid" 2>/dev/null || true' EXIT
        fi
        xcodebuildmcp simulator test --project-path RelayLab.xcodeproj --scheme "$scheme" \
            --derived-data-path .build/Xcode --simulator-name "${SIMULATOR:-iPhone 17}" \
            --use-latest-os --json '{"extraArgs":["-parallel-testing-enabled","NO"]}'
        if [ "$scheme" = RelayLabE1 ]; then
            kill "$origin_pid"
            wait "$origin_pid" 2>/dev/null || true
            trap - EXIT
        fi
        xcodebuildmcp device build --project-path RelayLab.xcodeproj --scheme "$scheme" \
            --derived-data-path .build/Xcode --configuration Release --extra-args CODE_SIGNING_ALLOWED=NO
    done
fi
