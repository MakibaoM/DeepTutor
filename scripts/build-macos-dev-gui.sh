#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${OPEN_DEEPTUTOR_TARGET:-macos-arm64}"
DESKTOP_HOME="${DEEPTUTOR_DESKTOP_HOME:-}"
SKIP_TESTS=0
KEEP_SNAPSHOT=0
KEEP_DESKTOP_HOME=0
CLEAN_DESKTOP_HOME=0
INSTALL_DEPS=1
SNAPSHOT_ROOT=""

usage() {
  cat <<'EOF'
Usage: scripts/build-macos-dev-gui.sh [options]

Build the current worktree into a disposable macOS runtime, run smoke checks,
and launch the Electron development GUI.

Options:
  --target ID       macos-arm64 (default) or macos-x64
  --home PATH       Desktop test home (default: a new temporary home)
  --skip-tests      Skip the desktop Electron test suite
  --keep-snapshot   Keep the temporary source snapshot after exit
  --keep-home       Keep the default temporary desktop home after exit
  --no-install-deps Do not install missing desktop dependencies
  -h, --help        Show this help
EOF
}

die() {
  printf 'build-macos-dev-gui: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ "$KEEP_SNAPSHOT" != 1 && -n "$SNAPSHOT_ROOT" ]]; then
    rm -rf "$SNAPSHOT_ROOT"
  fi
  if [[ "$CLEAN_DESKTOP_HOME" == 1 && "$KEEP_DESKTOP_HOME" != 1 && -n "$DESKTOP_HOME" ]]; then
    rm -rf "$DESKTOP_HOME"
  fi
}
trap cleanup EXIT INT TERM

while (($# > 0)); do
  case "$1" in
    --target)
      (($# >= 2)) || die "--target requires an id"
      TARGET="$2"
      shift 2
      ;;
    --home)
      (($# >= 2)) || die "--home requires a path"
      DESKTOP_HOME="$2"
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --keep-snapshot)
      KEEP_SNAPSHOT=1
      shift
      ;;
    --keep-home)
      KEEP_DESKTOP_HOME=1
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
command -v git >/dev/null || die "git is required"
command -v node >/dev/null || die "Node.js is required"
command -v npm >/dev/null || die "npm is required"
command -v uv >/dev/null || die "uv is required"
git -C "$ROOT" rev-parse --show-toplevel >/dev/null || die "run this from a Git checkout"
if [[ ! -d "$ROOT/apps/desktop/node_modules/electron" ]]; then
  if ((INSTALL_DEPS == 0)); then
    die "desktop dependencies are missing; run `npm ci` in apps/desktop"
  fi
  printf 'Installing desktop Electron dependencies...\n'
  (cd "$ROOT/apps/desktop" && npm ci)
fi

SNAPSHOT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/deeptutor-macos-dev.XXXXXX")"
SOURCE="$SNAPSHOT_ROOT/source"
mkdir -p "$SOURCE"

printf 'Creating disposable source snapshot: %s\n' "$SOURCE"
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
  commit -qm "Local macOS development snapshot"

ln -s "$ROOT/apps/desktop/node_modules" "$SOURCE/apps/desktop/node_modules"

cd "$SOURCE/apps/desktop"
printf 'Building disposable macOS runtime (%s)...\n' "$TARGET"
node scripts/build-runtime.mjs --target "$TARGET" --new-key

TARGET_NODE_BIN="$SOURCE/apps/desktop/.local/$TARGET/node/bin/node"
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

if [[ -z "$DESKTOP_HOME" ]]; then
  DESKTOP_HOME="$(mktemp -d "${TMPDIR:-/tmp}/deeptutor-desktop-home.XXXXXX")"
  CLEAN_DESKTOP_HOME=1
fi
mkdir -p "$DESKTOP_HOME"
export OPEN_DEEPTUTOR_TEST_HOME="$DESKTOP_HOME"

printf '\nLaunching the macOS development GUI.\n'
printf '  Desktop home: %s\n' "$DESKTOP_HOME"
printf '  Source snapshot: %s\n' "$SOURCE"
if [[ "$CLEAN_DESKTOP_HOME" == 1 && "$KEEP_DESKTOP_HOME" != 1 ]]; then
  printf 'The temporary desktop home will be removed on exit.\n'
fi
printf 'Press Ctrl+C to stop the GUI and clean up temporary files.\n'
npm start
