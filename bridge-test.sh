#!/bin/bash
set -eu
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"
MCP_BIN="${BLUESKI_APP_OUT:-$PWD/../Blueski.app}/Contents/MacOS/blueski-mcp"
if [ ! -x "$MCP_BIN" ]; then
    echo "Error: $MCP_BIN not found. Run ./build.sh first." >&2
    exit 1
fi
SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    Commands.swift Browser.swift Desktop.swift CompanionAndConfirm.swift Session.swift \
    Keys.swift Input.swift Voice.swift SpeechIntent.swift WindowWatch.swift HandsFree.swift \
    Intelligence.swift FrameGate.swift KeychainStore.swift MacTools.swift CameraCapture.swift LiveTasks.swift \
    GeminiLive.swift RealtimeAudio.swift LocalSTT.swift SpeculativeEngine.swift TaskVerifier.swift \
    StreamPlanner.swift LocalModels.swift AppNotesAndRoutines.swift OnboardingAndUpdater.swift \
    BlueskiLogo.swift Agent.swift Planner.swift SpeechOutput.swift Providers.swift \
    HarnessBrains.swift CodexAppServer.swift ReflexEngine.swift Bridge.swift \
    tests/BridgeTests.swift -o "$dir/test"
"$dir/test" "$MCP_BIN"
