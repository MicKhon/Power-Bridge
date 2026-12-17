#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
xcrun swiftc -module-cache-path "$stage/module-cache" \
    Sources/Protocol.swift Tests/WirePeer/main.swift -o "$stage/SwiftWirePeer"
dotnet build Tests/Windows/WindowsTests.csproj -c Release --artifacts-path "$stage/build" \
    -p:NuGetAudit=false --ignore-failed-sources --nologo --verbosity quiet
dotnet "$stage/build/bin/WindowsTests/release/WindowsTests.dll" "$stage/SwiftWirePeer" "$stage"
