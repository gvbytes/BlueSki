#!/bin/bash
set -eu
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"

COMMON_APP_FILES=(
    Commands.swift Browser.swift Desktop.swift CompanionAndConfirm.swift Session.swift
    Keys.swift Input.swift Voice.swift SpeechIntent.swift WindowWatch.swift HandsFree.swift
    Intelligence.swift FrameGate.swift KeychainStore.swift MacTools.swift CameraCapture.swift LiveTasks.swift
    GeminiLive.swift RealtimeAudio.swift LocalSTT.swift SpeculativeEngine.swift TaskVerifier.swift
    StreamPlanner.swift LocalModels.swift AppNotesAndRoutines.swift OnboardingAndUpdater.swift
    BlueskiLogo.swift Agent.swift Planner.swift SpeechOutput.swift Providers.swift
    HarnessBrains.swift CodexAppServer.swift ReflexEngine.swift Bridge.swift
)

SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi

swiftc "${SWIFT_FLAGS[@]}" Commands.swift Browser.swift Keys.swift ReflexEngine.swift Intelligence.swift FrameGate.swift KeychainStore.swift MacTools.swift tests/Tests.swift -o "$dir/commands"
"$dir/commands"
swiftc "${SWIFT_FLAGS[@]}" Desktop.swift Keys.swift Input.swift tests/InputTests.swift -o "$dir/events"
"$dir/events"
if [[ "${1:-}" == "--ui" ]]; then
    swiftc "${SWIFT_FLAGS[@]}" Desktop.swift Keys.swift Input.swift tests/AppKitTests.swift -o "$dir/ui"
    "$dir/ui"
    swiftc "${SWIFT_FLAGS[@]}" Desktop.swift Keys.swift Input.swift Commands.swift Browser.swift ReflexEngine.swift Intelligence.swift FrameGate.swift KeychainStore.swift MacTools.swift tests/BrowserTypingTests.swift -o "$dir/browser"
    "$dir/browser"
fi
swiftc "${SWIFT_FLAGS[@]}" "${COMMON_APP_FILES[@]}" tests/VoiceTests.swift -o "$dir/voice"
"$dir/voice"
./navigation-test.sh --compile-only
