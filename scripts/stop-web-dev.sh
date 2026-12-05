#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON_BIN="${PYTHON:-python3}"
HOME_DIR="${DEEPTUTOR_HOME:-$ROOT/data/web-dev}"
ALL=0

usage() {
  cat <<'EOF'
Usage: scripts/stop-web-dev.sh [options]

Stop backend and frontend processes started by scripts/start-web-dev.sh.

Options:
  --home PATH   Stop the instance for this runtime home
  --all         Stop every project development instance
  -h, --help    Show this help
EOF
}

die() {
  printf 'stop-web-dev: %s\n' "$*" >&2
  exit 1
}

while (($# > 0)); do
  case "$1" in
    --home)
      (($# >= 2)) || die "--home requires a path"
      HOME_DIR="$2"
      shift 2
      ;;
    --all)
      ALL=1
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

command -v "$PYTHON_BIN" >/dev/null || die "Python is not available: $PYTHON_BIN"
REGISTRY_DIR="$ROOT/data/web-dev-processes"

read_process_field() {
  local file="$1"
  local field="$2"
  "$PYTHON_BIN" - "$file" "$field" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    value = json.load(handle).get(sys.argv[2])
if not isinstance(value, int) or value <= 0:
    raise SystemExit(1)
print(value)
PY
}

process_command() {
  ps -p "$1" -o command= 2>/dev/null || true
}

process_parent() {
  ps -p "$1" -o ppid= 2>/dev/null | tr -d ' ' || true
}

child_commands() {
  ps -eo pid=,ppid=,command= 2>/dev/null \
    | awk -v parent="$1" '$2 == parent { print }' \
    || true
}

process_family_commands() {
  ps -eo pid=,ppid=,command= 2>/dev/null \
    | awk -v target="$1" '
        { parent[$1] = $2; command[$1] = $0 }
        END {
          current = target
          while (current > 0) {
            print command[current]
            current = parent[current]
          }
        }
      ' \
    || true
}

descendant_pids() {
  ps -eo pid=,ppid= 2>/dev/null \
    | awk -v root="$1" '
        { parent[$1] = $2 }
        END {
          for (pid in parent) {
            current = pid
            while (current > 0) {
              if (current == root) {
                print pid
                break
              }
              current = parent[current]
            }
          }
        }
      ' \
    || true
}

process_running() {
  local pid="$1"
  kill -0 "$pid" 2>/dev/null || return 1
  local state
  state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
  [[ "$state" != Z* ]]
}

stop_tree() {
  local pid="$1"
  local target
  for target in $(descendant_pids "$pid") "$pid"; do
    kill -TERM "$target" 2>/dev/null || true
  done
  for _ in 1 2 3 4 5; do
    if ! process_running "$pid"; then
      return 0
    fi
    sleep 1
  done
  for target in $(descendant_pids "$pid") "$pid"; do
    kill -KILL "$target" 2>/dev/null || true
  done
}

stop_process() {
  local pid="$1"
  local kind="$2"
  local port="$3"
  if ! process_running "$pid"; then
    printf '  %s process is already stopped.\n' "$kind"
    return 0
  fi

  local command
  command="$(process_command "$pid")"
  case "$kind" in
    backend)
      if [[ "$command" != *"deeptutor_cli.main"* || "$command" != *"--port $port"* ]]; then
        printf '  refusing to stop PID %s: not the recorded backend\n' "$pid" >&2
        return 1
      fi
      ;;
    frontend)
      if [[ "$command" != *"next dev"* && "$command" != *"npm run dev"* ]]; then
        if [[ "$(child_commands "$pid")" != *"npm run dev"* ]]; then
          printf '  refusing to stop PID %s: not the recorded frontend\n' "$pid" >&2
          return 1
        fi
      fi
      ;;
  esac

  if stop_tree "$pid"; then
    printf '  %s process stopped.\n' "$kind"
  else
    printf '  %s process force-stopped.\n' "$kind"
  fi
}

remove_record() {
  local file="$1"
  local backend_pid="$2"
  local frontend_pid="$3"
  rm -f "$file"
  rm -f "$REGISTRY_DIR/$backend_pid-$frontend_pid.json"
}

stop_record() {
  local file="$1"
  printf 'Stopping %s\n' "$file"

  local backend_pid frontend_pid backend_port frontend_port
  backend_pid="$(read_process_field "$file" backend_pid || true)"
  frontend_pid="$(read_process_field "$file" frontend_pid || true)"
  backend_port="$(read_process_field "$file" backend_port || true)"
  frontend_port="$(read_process_field "$file" frontend_port || true)"
  if [[ -z "$backend_pid" || -z "$frontend_pid" || -z "$backend_port" || -z "$frontend_port" ]]; then
    printf '  invalid process record\n' >&2
    return 1
  fi

  local failed=0
  stop_process "$frontend_pid" frontend "$frontend_port" || failed=1
  stop_process "$backend_pid" backend "$backend_port" || failed=1
  if ((failed == 0)); then
    remove_record "$file" "$backend_pid" "$frontend_pid"
  fi
  return "$failed"
}

listening_pid() {
  command -v lsof >/dev/null || return 1
  lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | sed -n '1p'
}

process_cwd() {
  command -v lsof >/dev/null || return 0
  lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'
}

configured_port() {
  local field="$1"
  local fallback="$2"
  "$PYTHON_BIN" - "$ROOT/data/user/settings/system.json" "$field" "$fallback" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        value = json.load(handle).get(sys.argv[2])
except (OSError, ValueError):
    value = None
print(int(value) if isinstance(value, int) and 1 <= value <= 65535 else sys.argv[3])
PY
}

frontend_root_pid() {
  local current="$1"
  local root="$1"
  local command
  while [[ "$current" =~ ^[0-9]+$ ]] && ((current > 1)); do
    command="$(process_command "$current")"
    if [[ "$command" == *"npm run dev"* || "$command" == *"/scripts/dev.mjs"* ]]; then
      root="$current"
    fi
    current="$(process_parent "$current")"
  done
  printf '%s\n' "$root"
}

stop_project_frontend() {
  local port="$1"
  local pid
  pid="$(listening_pid "$port" || true)"
  [[ -n "$pid" ]] || return 0

  local family
  family="$(process_family_commands "$pid")"
  if [[ "$family" != *"$ROOT/web/node_modules/next"* \
    && "$family" != *"$ROOT/web/scripts/dev.mjs"* \
    && "$family" != *"$ROOT/scripts/start-web-dev.sh"* ]]; then
    printf '  refusing to stop port %s: PID %s is not this project frontend\n' "$port" "$pid" >&2
    return 1
  fi

  local root
  root="$(frontend_root_pid "$pid")"
  printf 'Stopping project frontend on port %s (PID %s)\n' "$port" "$root"
  if stop_tree "$root"; then
    printf '  frontend process stopped.\n'
  else
    printf '  frontend process force-stopped.\n'
  fi
}

stop_project_backend() {
  local port="$1"
  local pid
  pid="$(listening_pid "$port" || true)"
  [[ -n "$pid" ]] || return 0

  local family
  family="$(process_family_commands "$pid")"
  if [[ "$family" != *"deeptutor serve"* \
    && "$family" != *"deeptutor_cli.main serve"* \
    && "$family" != *"uvicorn deeptutor.api.main"* ]]; then
    printf '  refusing to stop port %s: PID %s is not this project backend\n' "$port" "$pid" >&2
    return 1
  fi
  if [[ "$family" != *"$ROOT/"* && "$(process_cwd "$pid")" != "$ROOT" ]]; then
    printf '  refusing to stop port %s: PID %s belongs to another checkout\n' "$port" "$pid" >&2
    return 1
  fi

  printf 'Stopping project backend on port %s (PID %s)\n' "$port" "$pid"
  if stop_tree "$pid"; then
    printf '  backend process stopped.\n'
  else
    printf '  backend process force-stopped.\n'
  fi
}

RECORD_FILES=()
if ((ALL)); then
  if [[ -d "$REGISTRY_DIR" ]]; then
    for file in "$REGISTRY_DIR"/*.json; do
      [[ -f "$file" ]] && RECORD_FILES[${#RECORD_FILES[@]}]="$file"
    done
  fi
  while IFS= read -r file; do
    [[ -n "$file" ]] && RECORD_FILES[${#RECORD_FILES[@]}]="$file"
  done < <(find "$ROOT/data" "$HOME_DIR" -type f -name 'web-dev-processes.json' -print 2>/dev/null)
else
  PROCESS_FILE="$HOME_DIR/web-dev-processes.json"
  [[ -f "$PROCESS_FILE" ]] || die "no development process file found: $PROCESS_FILE"
  RECORD_FILES[0]="$PROCESS_FILE"
fi

result=0
if ((${#RECORD_FILES[@]} > 0)); then
  for file in "${RECORD_FILES[@]}"; do
    stop_record "$file" || result=1
  done
elif ((ALL == 0)); then
  die "no project development process records found"
fi

if ((ALL)); then
  command -v lsof >/dev/null || die "lsof is required to discover project services for --all"
  FRONTEND_PORT="$(configured_port frontend_port 3782)"
  BACKEND_PORT="$(configured_port backend_port 8001)"
  for port in 3000 "$FRONTEND_PORT"; do
    stop_project_frontend "$port" || result=1
  done
  stop_project_backend "$BACKEND_PORT" || result=1
fi
exit "$result"
