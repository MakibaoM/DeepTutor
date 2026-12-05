#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${OPEN_DEEPTUTOR_TARGET:-macos-arm64}"
SKIP_TESTS=0
NOTARIZE=0
INSTALL_DEPS=1

usage() {
  cat <<'EOF'
Usage: scripts/build-macos-release.sh [options]

Build, smoke-test, package and validate a macOS production DMG from committed
source. The runtime signing key is required; --new-key is intentionally not
used here.

Options:
  --target ID   macos-arm64 (default) or macos-x64
  --skip-tests  Skip the desktop Electron test suite
  --notarize    Submit and staple the DMG after packaging
  --no-install-deps  Skip the automatic desktop `npm ci`
  -h, --help    Show this help

Required signing inputs:
  .local/signing-private.pem or OPEN_DEEPTUTOR_SIGNING_KEY
  APPLE_SIGNING_IDENTITY for Developer ID app signing

Notarization additionally requires APPLE_ID, APPLE_TEAM_ID and
APPLE_APP_PASSWORD.
EOF
}

die() {
  printf 'build-macos-release: %s\n' "$*" >&2
  exit 1
}

while (($# > 0)); do
  case "$1" in
    --target)
      (($# >= 2)) || die "--target requires an id"
      TARGET="$2"
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --notarize)
      NOTARIZE=1
      shift
      ;;
    --no-install-deps)
      INSTALL_DEPS=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1"
      ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "macOS is required"
[[ "$TARGET" == "macos-arm64" || "$TARGET" == "macos-x64" ]] || die "unsupported target: $TARGET"
git -C "$ROOT" rev-parse --show-toplevel >/dev/null || die "run this from a Git checkout"
[[ -z "$(git -C "$ROOT" status --porcelain)" ]] || die "the production build requires a clean committed worktree"

DESKTOP="$ROOT/apps/desktop"
[[ -f "$DESKTOP/.local/signing-private.pem" || -n "${OPEN_DEEPTUTOR_SIGNING_KEY:-}" ]] \
  || die "missing runtime signing key; restore .local/signing-private.pem or set OPEN_DEEPTUTOR_SIGNING_KEY"
[[ -n "${APPLE_SIGNING_IDENTITY:-}" ]] \
  || die "missing APPLE_SIGNING_IDENTITY; production apps must be Developer ID signed"

VERSION="$(sed -n 's/^__version__ = "\([^"]*\)".*/\1/p' "$ROOT/deeptutor/__version__.py")"
[[ -n "$VERSION" ]] || die "could not read the DeepTutor version"
case "$TARGET" in
  macos-arm64)
    APP_DIR="Open DeepTutor-darwin-arm64"
    ARTIFACT="Open-DeepTutor-MacOS-Apple-Silicon"
    ;;
  macos-x64)
    APP_DIR="Open DeepTutor-darwin-x64"
    ARTIFACT="Open-DeepTutor-MacOS-Intel"
    ;;
esac

cd "$DESKTOP"
if ((INSTALL_DEPS)); then
  npm ci
elif [[ ! -d "$DESKTOP/node_modules/electron" ]]; then
  die "desktop dependencies are missing; run `npm ci` in apps/desktop"
fi

printf 'Building production macOS runtime (%s)...\n' "$TARGET"
node scripts/build-runtime.mjs --target "$TARGET"
TARGET_NODE_BIN="$DESKTOP/.local/$TARGET/node/bin/node"
[[ -x "$TARGET_NODE_BIN" ]] || die "target Node.js was not created: $TARGET_NODE_BIN"
PATH="$(dirname "$TARGET_NODE_BIN"):$PATH"
export PATH

printf 'Running desktop checks with %s...\n' "$("$TARGET_NODE_BIN" --version)"
npm run check
if ((SKIP_TESTS == 0)); then
  npm test
else
  printf 'Skipping desktop tests by request.\n'
fi
node scripts/smoke.mjs --target "$TARGET"
node scripts/package.mjs --target "$TARGET"

APP="$DESKTOP/out/$APP_DIR/Open DeepTutor.app"
DMG="$DESKTOP/out/$ARTIFACT-v$VERSION.dmg"
[[ -d "$APP" ]] || die "packaged .app was not found: $APP"
[[ -f "$DMG" ]] || die "packaged DMG was not found: $DMG"

codesign --verify --deep --strict --verbose=2 "$APP"
printf '\nProduction artifacts:\n  %s\n  %s\n' "$APP" "$DMG"
shasum -a 256 "$DMG"

if ((NOTARIZE)); then
  [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]] \
    || die "--notarize requires APPLE_ID, APPLE_TEAM_ID and APPLE_APP_PASSWORD"
  DMG_COUNT="$(find "$DESKTOP/out" -maxdepth 1 -type f -name '*.dmg' -print | wc -l | tr -d ' ')"
  [[ "$DMG_COUNT" == 1 ]] || die "notarization expects exactly one DMG in apps/desktop/out"
  node scripts/notarize.mjs
  printf 'Notarization completed and the DMG was stapled.\n'
else
  printf 'Notarization was skipped. Re-run with --notarize when Apple credentials are available.\n'
fi
