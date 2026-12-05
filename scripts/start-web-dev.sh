#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON_BIN="${PYTHON:-python3}"
NPM_BIN="${NPM:-npm}"
HOME_DIR="${DEEPTUTOR_HOME:-$ROOT/data/web-dev}"
BACKEND_PORT="${BACKEND_PORT:-8001}"
FRONTEND_PORT="${FRONTEND_PORT:-3782}"
OPEN_BROWSER=1
INSTALL_DEPS=1

if [[ -n "${PYTHON:-}" ]]; then
  PYTHON_BIN="$PYTHON"
elif [[ -x "$ROOT/.venv/bin/python" ]]; then
  PYTHON_BIN="$ROOT/.venv/bin/python"
else
  PYTHON_BIN="python3"
fi

usage() {
  cat <<'EOF'
Usage: scripts/start-web-dev.sh [options]

Start the DeepTutor backend and Web development server on loopback.

Options:
  --home PATH           Runtime home (default: data/web-dev or $DEEPTUTOR_HOME)
  --backend-port PORT   Backend port (default: 8001 or $BACKEND_PORT)
  --frontend-port PORT  Frontend port (default: 3782 or $FRONTEND_PORT)
  --no-browser          Do not open the browser
  --no-install-deps     Do not install missing project dependencies
  -h, --help            Show this help
EOF
}

die() {
  printf 'start-web-dev: %s\n' "$*" >&2
  exit 1
}

while (($# > 0)); do
  case "$1" in
    --home)
      (($# >= 2)) || die "--home requires a path"
      HOME_DIR="$2"
      shift 2
      ;;
    --backend-port)
      (($# >= 2)) || die "--backend-port requires a number"
      BACKEND_PORT="$2"
      shift 2
      ;;
    --frontend-port)
      (($# >= 2)) || die "--frontend-port requires a number"
      FRONTEND_PORT="$2"
      shift 2
      ;;
    --no-browser)
      OPEN_BROWSER=0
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

[[ "$(uname -s)" == "Darwin" || "$(uname -s)" == "Linux" ]] || die "this script supports macOS and Linux"
[[ "$BACKEND_PORT" =~ ^[0-9]+$ ]] || die "invalid backend port: $BACKEND_PORT"
[[ "$FRONTEND_PORT" =~ ^[0-9]+$ ]] || die "invalid frontend port: $FRONTEND_PORT"
((BACKEND_PORT >= 1 && BACKEND_PORT <= 65535)) || die "backend port is out of range"
((FRONTEND_PORT >= 1 && FRONTEND_PORT <= 65535)) || die "frontend port is out of range"
command -v "$PYTHON_BIN" >/dev/null || die "Python is not available: $PYTHON_BIN"
command -v "$NPM_BIN" >/dev/null || die "npm is not available: $NPM_BIN"
command -v curl >/dev/null || die "curl is required for readiness checks"

if ! PYTHONPATH="$ROOT" "$PYTHON_BIN" -c \
  'import deeptutor, fastapi, typer, uvicorn, yaml' >/dev/null 2>&1; then
  if ((INSTALL_DEPS == 0)); then
    die "Python dependencies are missing; install requirements/full.txt and the editable package"
  fi
  printf 'Installing DeepTutor Python development dependencies...\n'
  "$PYTHON_BIN" -m pip install -r "$ROOT/requirements/full.txt"
  "$PYTHON_BIN" -m pip install -e "$ROOT" --no-deps
  "$PYTHON_BIN" "$ROOT/scripts/install_extras.py" dev
fi
PYTHONPATH="$ROOT" "$PYTHON_BIN" -c \
  'import deeptutor, fastapi, typer, uvicorn, yaml' >/dev/null 2>&1 \
  || die "Python dependencies are still unavailable after installation"

if [[ ! -x "$ROOT/web/node_modules/.bin/next" ]]; then
  if ((INSTALL_DEPS == 0)); then
    die "Web dependencies are missing; run `npm ci --legacy-peer-deps` in web/"
  fi
  printf 'Installing Web development dependencies...\n'
  (cd "$ROOT/web" && "$NPM_BIN" ci --legacy-peer-deps)
fi

port_is_free() {
  "$PYTHON_BIN" - "$1" <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.socket()
try:
    sock.bind(("127.0.0.1", port))
except OSError:
    raise SystemExit(1)
finally:
    sock.close()
PY
}

port_is_free "$BACKEND_PORT" || die "backend port is already in use: $BACKEND_PORT"
port_is_free "$FRONTEND_PORT" || die "frontend port is already in use: $FRONTEND_PORT"

mkdir -p "$HOME_DIR"
export DEEPTUTOR_HOME="$HOME_DIR"
export BACKEND_PORT FRONTEND_PORT

if [[ ! -f "$HOME_DIR/data/user/settings/system.json" ]]; then
  printf 'Initializing development runtime home: %s\n' "$HOME_DIR"
  PYTHONPATH="$ROOT" "$PYTHON_BIN" -m deeptutor_cli.main init \
    --non-interactive --home "$HOME_DIR"
fi

API_URL="http://127.0.0.1:$BACKEND_PORT"
WEB_URL="http://127.0.0.1:$FRONTEND_PORT"
WEB_DIST_DIR=".next-dev-$FRONTEND_PORT"
WEB_TSCONFIG_NAME="tsconfig.deeptutor-dev-$FRONTEND_PORT.json"
PROCESS_FILE="$HOME_DIR/web-dev-processes.json"
REGISTRY_DIR="$ROOT/data/web-dev-processes"
REGISTRY_FILE=""
WEB_CONFIG_BACKUP_DIR=""
BACKEND_PID=""
FRONTEND_PID=""

process_running() {
  local pid="$1"
  kill -0 "$pid" 2>/dev/null || return 1
  local state
  state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
  [[ "$state" != Z* ]]
}

restore_web_config() {
  [[ -n "$WEB_CONFIG_BACKUP_DIR" ]] || return 0
  if [[ -f "$WEB_CONFIG_BACKUP_DIR/next-env.d.ts" ]]; then
    cp "$WEB_CONFIG_BACKUP_DIR/next-env.d.ts" "$ROOT/web/next-env.d.ts"
  fi
  if [[ -f "$WEB_CONFIG_BACKUP_DIR/tsconfig.json" ]]; then
    cp "$WEB_CONFIG_BACKUP_DIR/tsconfig.json" "$ROOT/web/tsconfig.json"
  fi
}

cleanup() {
  trap - EXIT INT TERM
  if [[ -n "$BACKEND_PID" ]]; then
    kill "$BACKEND_PID" 2>/dev/null || true
  fi
  if [[ -n "$FRONTEND_PID" ]]; then
    kill "$FRONTEND_PID" 2>/dev/null || true
  fi
  for _ in 1 2 3 4 5; do
    if ! process_running "$BACKEND_PID" && ! process_running "$FRONTEND_PID"; then
      break
    fi
    sleep 1
  done
  if process_running "$BACKEND_PID"; then
    kill -KILL "$BACKEND_PID" 2>/dev/null || true
  fi
  if process_running "$FRONTEND_PID"; then
    kill -KILL "$FRONTEND_PID" 2>/dev/null || true
  fi
  rm -rf "$ROOT/web/$WEB_DIST_DIR"
  rm -f "$ROOT/web/$WEB_TSCONFIG_NAME"
  rm -f "$PROCESS_FILE"
  if [[ -n "$REGISTRY_FILE" ]]; then
    rm -f "$REGISTRY_FILE"
  fi
  restore_web_config
  rm -rf "$WEB_CONFIG_BACKUP_DIR"
}
trap cleanup EXIT INT TERM

WEB_CONFIG_BACKUP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deeptutor-web-config.XXXXXX")"
cp "$ROOT/web/next-env.d.ts" "$WEB_CONFIG_BACKUP_DIR/next-env.d.ts"
cp "$ROOT/web/tsconfig.json" "$WEB_CONFIG_BACKUP_DIR/tsconfig.json"
cp "$ROOT/web/tsconfig.json" "$ROOT/web/$WEB_TSCONFIG_NAME"

printf 'Starting backend: %s\n' "$API_URL"
PYTHONPATH="$ROOT" "$PYTHON_BIN" -m deeptutor_cli.main serve \
  --host 127.0.0.1 --port "$BACKEND_PORT" --reload &
BACKEND_PID=$!

printf 'Starting frontend: %s\n' "$WEB_URL"
(
  cd "$ROOT/web"
  DEEPTUTOR_API_BASE_URL="$API_URL" \
  NEXT_PUBLIC_API_BASE="$API_URL" \
  DEEPTUTOR_NEXT_DIST_DIR="$WEB_DIST_DIR" \
  DEEPTUTOR_NEXT_TSCONFIG="$WEB_TSCONFIG_NAME" \
    "$NPM_BIN" run dev -- --hostname 127.0.0.1 --port "$FRONTEND_PORT"
) &
FRONTEND_PID=$!
mkdir -p "$REGISTRY_DIR"
REGISTRY_FILE="$REGISTRY_DIR/$BACKEND_PID-$FRONTEND_PID.json"
PROCESS_PAYLOAD="$(printf '{"backend_pid":%s,"frontend_pid":%s,"backend_port":%s,"frontend_port":%s,"started_at":%s}' \
  "$BACKEND_PID" "$FRONTEND_PID" "$BACKEND_PORT" "$FRONTEND_PORT" "$(date +%s)")"
printf '%s\n' "$PROCESS_PAYLOAD" > "$PROCESS_FILE"
printf '%s\n' "$PROCESS_PAYLOAD" > "$REGISTRY_FILE"

for _ in $(seq 1 120); do
  if curl -fsS "$API_URL/health/ready" >/dev/null 2>&1 \
    && curl -fsS "$WEB_URL" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

curl -fsS "$API_URL/health/ready" >/dev/null 2>&1 || die "backend did not become ready"
curl -fsS "$WEB_URL" >/dev/null 2>&1 || die "frontend did not become ready"
restore_web_config

printf '\nDeepTutor Web development environment is ready:\n'
printf '  Home:     %s\n' "$HOME_DIR"
printf '  Backend:  %s\n' "$API_URL"
printf '  Frontend: %s\n' "$WEB_URL"

if ((OPEN_BROWSER)); then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    open "$WEB_URL"
  elif command -v xdg-open >/dev/null; then
    xdg-open "$WEB_URL" >/dev/null 2>&1 || true
  fi
fi

printf 'Press Ctrl+C to stop both services.\n'
set +e
status=0
while :; do
  if ! process_running "$BACKEND_PID"; then
    wait "$BACKEND_PID"
    status=$?
    break
  fi
  if ! process_running "$FRONTEND_PID"; then
    wait "$FRONTEND_PID"
    status=$?
    break
  fi
  sleep 1
done
set -e
exit "$status"
