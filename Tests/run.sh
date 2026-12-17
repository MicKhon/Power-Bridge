#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -module-cache-path "$test_dir/module-cache" \
    Sources/Protocol.swift Sources/BluetoothRecovery.swift Sources/ScreenUpdate.swift Sources/ScreenshotText.swift \
    Sources/CloudTools.swift Sources/FrameAnalysis.swift Sources/WorkspaceLayout.swift Sources/WorkspaceStore.swift \
    Tests/CloudTests.swift Tests/WorkspaceTests.swift Tests/main.swift \
    -o "$test_dir/MacBridgeTests"
"$test_dir/MacBridgeTests"
