#!/bin/bash
# Exercise the real cache and URL loader with in-process media responses.
set -euo pipefail
cd "$(dirname "$0")"
core=../../ios/YaMusic/Core
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# A URLSession only uses protocols registered on its own configuration.
sed '/let config = URLSessionConfiguration.default/a\
        config.protocolClasses = [FixtureProtocol.self]
' "$core/Storage/FetchEngine.swift" >"$tmp/FetchEngine.swift"
storage=()
for file in "$core"/Storage/*.swift; do
    [[ "$file" == */FetchEngine.swift ]] || storage+=("$file")
done
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    "$core"/{Models,Settings,Network/QualityController}.swift "${storage[@]}" "$tmp/FetchEngine.swift" \
    CacheUpgradeTests.swift -o "$tmp/tests"
"$tmp/tests" "$tmp"
