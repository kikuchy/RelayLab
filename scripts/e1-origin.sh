#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -ne 1 ] || [ -z "$1" ]; then
    echo "使い方: ./scripts/e1-origin.sh <MacのLAN IP>" >&2
    exit 1
fi
if [ ! -x .venv/bin/python ] || [ ! -s .build/e1/key.pem ] || [ ! -s .build/e1/cert.pem ]; then
    echo "先に ./scripts/check.sh を実行してください。" >&2
    exit 1
fi
exec .venv/bin/python tools/origin.py --bind "$1" --cert .build/e1/cert.pem --key .build/e1/key.pem
