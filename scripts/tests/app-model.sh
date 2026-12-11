#!/bin/bash
# Compile the production queue and library against isolated in-memory collaborators.
set -euo pipefail
cd "$(dirname "$0")"
core=../../ios/YaMusic/Core
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^enum TokenStore {/,$d' "$core/AppModel.swift" >"$tmp/AppModel.swift"
sed 's/let base = FileManager.default.urls(for: .applicationSupportDirectory.*/let base = testRoot/' "$core/Library.swift" >"$tmp/Library.swift"
grep -q 'let base = testRoot' "$tmp/Library.swift"
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    "$core/Models.swift" "$tmp/AppModel.swift" "$tmp/Library.swift" AppModelTests.swift -o "$tmp/tests"
"$tmp/tests" "$tmp"
