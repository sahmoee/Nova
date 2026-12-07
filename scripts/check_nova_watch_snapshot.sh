#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d -t nova-watch-tests)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 NovaWatch/NovaWatchSnapshot.swift scripts/fixtures/NovaWatchSnapshotChecks.swift -o "$scratch/check"
"$scratch/check"
