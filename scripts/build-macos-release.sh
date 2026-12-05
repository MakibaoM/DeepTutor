#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${OPEN_DEEPTUTOR_TARGET:-macos-arm64}"
OUTPUT_DIR="${DEEPTUTOR_RELEASE_DIR:-$ROOT/apps/desktop/dist}"
SKIP_TESTS=0
NOTARIZE=0
INSTALL_DEPS=1
CREATE_ARCHIVE=1
LOCAL=0
SNAPSHOT_ROOT=""

usage() {
  cat <<'EOF'
Usage: scripts/build-macos-release.sh [options]

Build, smoke-test, package and validate a macOS production DMG from committed
source. Production mode requires the release runtime key and Developer ID.

Options:
  --target ID        macos-arm64 (default) or macos-x64
  --output-dir PATH  Offline bundle output root (default: apps/desktop/dist)
  --local           Build from the current worktree with a throwaway core key
                    and optional ad-hoc app signing
  --skip-tests       Skip the desktop Electron test suite
  --notarize         Submit and staple the DMG after packaging
  --no-archive       Keep the bundle directory but skip the offline ZIP
  --no-install-deps  Skip the automatic desktop `npm ci`
  -h, --help         Show this help

Required signing inputs:
  .local/signing-private.pem or OPEN_DEEPTUTOR_SIGNING_KEY
  APPLE_SIGNING_IDENTITY for Developer ID app signing

--local does not require those signing inputs. It creates a throwaway core
identity in a temporary source snapshot and uses ad-hoc app signing unless
APPLE_SIGNING_IDENTITY is already configured.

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
    --output-dir)
      (($# >= 2)) || die "--output-dir requires a path"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --local)
      LOCAL=1
      shift
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --notarize)
      NOTARIZE=1
      shift
      ;;
    --no-archive)
      CREATE_ARCHIVE=0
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

cleanup() {
  if [[ -n "$SNAPSHOT_ROOT" ]]; then
    rm -rf "$SNAPSHOT_ROOT"
  fi
}
trap cleanup EXIT INT TERM

[[ "$(uname -s)" == "Darwin" ]] || die "macOS is required"
[[ "$TARGET" == "macos-arm64" || "$TARGET" == "macos-x64" ]] || die "unsupported target: $TARGET"
command -v git >/dev/null || die "git is required"
command -v python3 >/dev/null || die "python3 is required"
command -v hdiutil >/dev/null || die "hdiutil is required"
command -v ditto >/dev/null || die "ditto is required"
git -C "$ROOT" rev-parse --show-toplevel >/dev/null || die "run this from a Git checkout"
case "$OUTPUT_DIR" in
  /*) ;;
  *) OUTPUT_DIR="$ROOT/$OUTPUT_DIR" ;;
esac

if ((LOCAL == 0)); then
  [[ -z "$(git -C "$ROOT" status --porcelain)" ]] \
    || die "the production build requires a clean committed worktree"
  [[ -f "$ROOT/apps/desktop/.local/signing-private.pem" || -n "${OPEN_DEEPTUTOR_SIGNING_KEY:-}" ]] \
    || die "missing runtime signing key; restore .local/signing-private.pem or set OPEN_DEEPTUTOR_SIGNING_KEY"
  [[ -n "${APPLE_SIGNING_IDENTITY:-}" ]] \
    || die "missing APPLE_SIGNING_IDENTITY; production apps must be Developer ID signed"
elif ((NOTARIZE)); then
  die "--notarize is unavailable in --local mode; use production signing"
fi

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

BUILD_ROOT="$ROOT"
if ((LOCAL)); then
  SNAPSHOT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/deeptutor-macos-release.XXXXXX")"
  SOURCE="$SNAPSHOT_ROOT/source"
  mkdir -p "$SOURCE"
  printf 'Creating local release source snapshot: %s\n' "$SOURCE"
  git -C "$ROOT" archive --format=tar HEAD | tar -xf - -C "$SOURCE"
  if [[ -n "$(git -C "$ROOT" status --porcelain)" ]]; then
    git -C "$ROOT" diff --binary HEAD > "$SNAPSHOT_ROOT/worktree.patch"
    if [[ -s "$SNAPSHOT_ROOT/worktree.patch" ]]; then
      git -C "$SOURCE" apply "$SNAPSHOT_ROOT/worktree.patch"
    fi
    while IFS= read -r -d '' file; do
      mkdir -p "$SOURCE/$(dirname "$file")"
      cp "$ROOT/$file" "$SOURCE/$file"
    done < <(git -C "$ROOT" ls-files --others --exclude-standard -z)
  fi
  git -C "$SOURCE" init -q
  git -C "$SOURCE" add -A
  git -C "$SOURCE" \
    -c user.name="DeepTutor Local Build" \
    -c user.email="local-build@invalid" \
    commit -qm "Local macOS offline package"
  ln -s "$ROOT/apps/desktop/node_modules" "$SOURCE/apps/desktop/node_modules"
  BUILD_ROOT="$SOURCE"
fi
DESKTOP="$BUILD_ROOT/apps/desktop"

if ((INSTALL_DEPS)) && [[ ! -d "$ROOT/apps/desktop/node_modules/electron" ]]; then
  (cd "$ROOT/apps/desktop" && npm ci)
elif [[ ! -d "$ROOT/apps/desktop/node_modules/electron" ]]; then
  die "desktop dependencies are missing; run `npm ci` in apps/desktop"
fi

cd "$DESKTOP"
if ((LOCAL)); then
  printf 'Building local offline macOS runtime (%s) with a throwaway key...\n' "$TARGET"
  node scripts/build-runtime.mjs --target "$TARGET" --new-key
else
  printf 'Building production macOS runtime (%s)...\n' "$TARGET"
  node scripts/build-runtime.mjs --target "$TARGET"
fi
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

# notarize.mjs accepts exactly one DMG in apps/desktop/out.
mkdir -p "$DESKTOP/out"
find "$DESKTOP/out" -maxdepth 1 -type f -name '*.dmg' -delete
node scripts/package.mjs --target "$TARGET"

APP="$DESKTOP/out/$APP_DIR/Open DeepTutor.app"
DMG="$DESKTOP/out/$ARTIFACT-v$VERSION.dmg"
[[ -d "$APP" ]] || die "packaged .app was not found: $APP"
[[ -f "$DMG" ]] || die "packaged DMG was not found: $DMG"

codesign --verify --deep --strict --verbose=2 "$APP"
hdiutil verify "$DMG" >/dev/null
printf '\nPackaged offline image:\n  %s\n' "$DMG"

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

RUNTIME_ID="$(python3 - "$DESKTOP/.local/$TARGET/seed/runtime.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    print(json.load(handle)["runtimeId"])
PY
)"
RUNTIME_COMMIT="$(python3 - "$DESKTOP/.local/$TARGET/seed/runtime.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    print(json.load(handle)["commit"])
PY
)"
if ((LOCAL)); then
  DIST_NAME="$ARTIFACT-v$VERSION-local"
  SIGNING_MODE="local-throwaway-core"
else
  DIST_NAME="$ARTIFACT-v$VERSION"
  SIGNING_MODE="production"
fi
DIST_DIR="$OUTPUT_DIR/$DIST_NAME"
ARCHIVE="$OUTPUT_DIR/$DIST_NAME-offline.zip"
mkdir -p "$OUTPUT_DIR"
rm -rf "$DIST_DIR"
rm -f "$ARCHIVE" "$ARCHIVE.sha256"
mkdir -p "$DIST_DIR"

cp "$DMG" "$DIST_DIR/"
cp "$ROOT/LICENSE" "$DIST_DIR/LICENSE"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$DIST_DIR/THIRD_PARTY_NOTICES.md"
printf '%s\n' \
  'Open DeepTutor offline macOS package' \
  '' \
  '1. Mount the DMG.' \
  '2. Drag Open DeepTutor.app into Applications.' \
  '3. Eject the DMG and launch Open DeepTutor.' \
  '' \
  'The DMG contains the complete Python, Node.js and Web runtime required offline.' \
  > "$DIST_DIR/INSTALL.txt"

python3 - \
  "$DIST_DIR/BUILD_INFO.json" \
  "$VERSION" \
  "$TARGET" \
  "$RUNTIME_ID" \
  "$RUNTIME_COMMIT" \
  "$SIGNING_MODE" \
  "$ROOT" <<'PY'
import datetime
import json
import subprocess
import sys

output, version, target, runtime_id, runtime_commit, signing_mode, root = sys.argv[1:]
commit = subprocess.check_output(
    ["git", "-C", root, "rev-parse", "HEAD"],
    text=True,
).strip()
payload = {
    "product": "Open DeepTutor",
    "version": version,
    "target": target,
    "runtimeId": runtime_id,
    "runtimeCommit": runtime_commit,
    "sourceCommit": commit,
    "sourceDirty": bool(subprocess.check_output(
        ["git", "-C", root, "status", "--porcelain"],
        text=True,
    ).strip()),
    "signingMode": signing_mode,
    "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "offline": True,
}
with open(output, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")
PY

(
  cd "$DIST_DIR"
  shasum -a 256 \
    "$(basename "$DMG")" \
    BUILD_INFO.json \
    INSTALL.txt \
    LICENSE \
    THIRD_PARTY_NOTICES.md \
    > SHA256SUMS
  shasum -a 256 -c SHA256SUMS >/dev/null
)

if ((CREATE_ARCHIVE)); then
  ditto -c -k --sequesterRsrc --keepParent "$DIST_DIR" "$ARCHIVE"
  shasum -a 256 "$ARCHIVE" > "$ARCHIVE.sha256"
fi

printf '\nOffline distribution bundle:\n  %s\n' "$DIST_DIR"
if ((CREATE_ARCHIVE)); then
  printf '  %s\n  %s\n' "$ARCHIVE" "$ARCHIVE.sha256"
fi
printf '\nChecksums:\n'
cat "$DIST_DIR/SHA256SUMS"
