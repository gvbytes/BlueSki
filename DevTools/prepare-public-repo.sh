#!/bin/bash
# Export a clean, zero-leak public repository copy ready for GitHub (excludes private Chat/, History/, Releases/, Research/, HANDOFF.md, engine/target/).
# Usage: ./DevTools/prepare-public-repo.sh [output-dir]
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/../Blueski-Public}"

case "$OUT" in
    ""|"/"|"."|".."|"$HOME"|"$HOME/"|"$ROOT"|"$ROOT/")
        echo "Refusing unsafe output directory: '$OUT'" >&2
        exit 1
        ;;
esac

# Reserve a fresh directory atomically. Never clear a checkout, user files or a symlink.
if ! mkdir -- "$OUT"; then
    echo "Choose a new destination under an existing directory. Existing folders will not be replaced." >&2
    exit 1
fi
mkdir -p "$OUT/engine/src" "$OUT/tests" "$OUT/DevTools" "$OUT/assets" "$OUT/.github/workflows" "$OUT/.github/ISSUE_TEMPLATE"

cp "$ROOT"/*.swift "$OUT/"
cp "$ROOT"/*.sh "$OUT/"
cp \
    "$ROOT/Info.plist" \
    "$ROOT/Blueski.icns" \
    "$ROOT/LICENSE" \
    "$ROOT/README.md" \
    "$ROOT/SECURITY.md" \
    "$ROOT/BENCHMARKS.md" \
    "$ROOT/INTEGRATIONS.md" \
    "$ROOT/CONTRIBUTING.md" \
    "$ROOT/CODE_OF_CONDUCT.md" \
    "$ROOT/CHANGELOG.md" \
    "$ROOT/mcp.example.json" \
    "$ROOT/.gitignore" \
    "$OUT/"
cp "$ROOT/engine/Cargo.toml" "$ROOT/engine/Cargo.lock" "$ROOT/engine/deny.toml" "$OUT/engine/"
cp "$ROOT/engine/src/"*.rs "$OUT/engine/src/"
cp "$ROOT/tests/"*.swift "$OUT/tests/"
if [ -d "$ROOT/assets" ]; then
    cp "$ROOT/assets/"* "$OUT/assets/"
fi

for tool in \
    Blueski.entitlements \
    build-dmg.sh \
    ci-check.sh \
    icon.swift \
    local-identity.sh \
    prepare-public-repo.sh \
    setup-stt.sh \
    sign-manifest.swift \
    verify_clients.py; do
    cp "$ROOT/DevTools/$tool" "$OUT/DevTools/$tool"
done

cp "$ROOT/.github/workflows/"*.yml "$OUT/.github/workflows/"
cp "$ROOT/.github/ISSUE_TEMPLATE/"*.yml "$OUT/.github/ISSUE_TEMPLATE/"
cp "$ROOT/.github/PULL_REQUEST_TEMPLATE.md" "$ROOT/.github/dependabot.yml" "$OUT/.github/"

chmod +x "$OUT"/*.sh "$OUT/DevTools/"*.sh "$OUT/DevTools/sign-manifest.swift" 2>/dev/null || true

echo "==> Verifying clean public export at $OUT"
"$OUT/DevTools/ci-check.sh"
du -sh "$OUT"
echo "Clean public repository ready at: $OUT"
