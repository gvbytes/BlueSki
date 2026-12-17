#!/bin/bash
set -eu
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "${TMPDIR:-/tmp}/blueski-cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    RealtimeAudio.swift Voice.swift SpeechIntent.swift Commands.swift Browser.swift Keys.swift ReflexEngine.swift \
    FrameGate.swift KeychainStore.swift TaskVerifier.swift LocalModels.swift AppNotesAndRoutines.swift \
    Planner.swift Providers.swift HarnessBrains.swift CodexAppServer.swift Intelligence.swift \
    tests/ModelTests.swift -o "$dir/model"
"$dir/model"
