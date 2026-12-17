#!/bin/bash
# This opt-in test opens one real Wikipedia tab in Google Chrome.
# Pass --compile-only to verify compilation without opening Chrome.
set -eu
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"
SWIFT_FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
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
    tests/LiveNavigation.swift -o "$dir/test"
if [[ "${1:-}" == "--compile-only" ]]; then
    echo "LiveNavigation compiled cleanly."
    exit 0
fi
"$dir/test"
