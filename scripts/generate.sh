#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export IPHONEOS_DEPLOYMENT_TARGET=17.0
for target in aarch64-apple-ios-sim aarch64-apple-ios; do
    cargo build --locked --manifest-path core/Cargo.toml --release --target "$target"
done
# Only the public leaf is copied to RelayLabE1. Keep the Mac key across rebuilds.
umask 077
mkdir -p .build/e1
if [ ! -s .build/e1/key.pem ] || ! openssl x509 -checkend 86400 -noout -in .build/e1/cert.pem >/dev/null 2>&1; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=probe.invalid -addext subjectAltName=DNS:probe.invalid \
        -addext basicConstraints=critical,CA:FALSE -addext extendedKeyUsage=serverAuth \
        -days 30 -keyout .build/e1/key.pem -out .build/e1/cert.pem
fi
openssl x509 -in .build/e1/cert.pem -outform DER -out .build/e1/e1-origin.der
xcodegen generate
