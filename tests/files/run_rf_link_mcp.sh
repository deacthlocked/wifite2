cat << 'EOF' > "${HOME}/ctl_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
RUNNER_SCRIPT="${HOME}/run_rf_link_mcp.sh"
STOP_TIMEOUT="${RF_STOP_TIMEOUT:-5}"

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"
BOOT_LOG="${RF_LOG_DIR}/boot.log"

usage() {
    cat << 'USAGE'
Usage: ctl_rf_link_mcp.sh <status|logs|stop|restart> [args...]
  status                    Check running rf-link-mcp / wrapper processes and log paths (default)
  logs [tail-args]          Follow the log under RF_LOG_DIR (default: -n 50 -f)
  stop                      Send SIGTERM, wait STOP_TIMEOUT seconds, then SIGKILL if still alive
  restart [--rotate] [cmd...]
                            Stop, check/force rotation, and start rf-link-mcp detached
USAGE
}

find_pids() {
    local self_pid="$$"
    local parent_pid="${PPID:-0}"
    local pid cmd

    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f "(${MCP_SERVER_NAME}|run_rf_link_mcp\.sh|em_sonify_mcp_server\.py)" 2>/dev/null || true
    else
        for pid in /proc/[0-9]*/cmdline; do
            pid="${pid#/proc/}"
            pid="${pid%/cmdline}"
            [ -r "/proc/${pid}/cmdline" ] || continue
            cmd="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            case "$cmd" in
                *"${MCP_SERVER_NAME}"*|*"run_rf_link_mcp.sh"*|*"em_sonify_mcp_server.py"*)
                    printf '%s\n' "$pid"
                    ;;
            esac
        done
    fi | awk -v s="$self_pid" -v p="$parent_pid" '$1 != s && $1 != p && $1 != ""' | sort -u
}

cmd_status() {
    local pids
    pids="$(find_pids)"

    printf 'Service:  %s\n' "$MCP_SERVER_NAME"
    printf 'Log dir:  %s\n' "$RF_LOG_DIR"
    printf 'Log file: %s\n' "$LOG_FILE"

    if [ -n "$pids" ]; then
        printf 'Status:   RUNNING\n'
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            if [ -r "/proc/${pid}/cmdline" ]; then
                printf '  PID %s: %s\n' "$pid" "$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
            else
                printf '  PID %s\n' "$pid"
            fi
        done <<< "$pids"
    else
        printf 'Status:   STOPPED\n'
    fi

    if [ -f "$LOG_FILE" ]; then
        printf 'Log size: %s bytes\n' "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)"
    fi
}

cmd_logs() {
    mkdir -p "$RF_LOG_DIR"
    touch "$LOG_FILE"
    if [ "$#" -eq 0 ]; then
        set -- -n 50 -f
    fi
    if [ -f "$BOOT_LOG" ]; then
        printf 'Note: boot log also available at %s\n' "$BOOT_LOG" >&2
    fi
    exec tail "$@" "$LOG_FILE"
}

cmd_stop() {
    local pids remaining elapsed=0
    pids="$(find_pids)"

    if [ -z "$pids" ]; then
        echo "${MCP_SERVER_NAME} is not running."
        return 0
    fi

    echo "Sending SIGTERM to: $(tr '\n' ' ' <<< "$pids")"
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        kill -TERM "$pid" 2>/dev/null || true
    done <<< "$pids"

    while [ "$elapsed" -lt "$STOP_TIMEOUT" ]; do
        remaining="$(find_pids)"
        [ -z "$remaining" ] && {
            echo "${MCP_SERVER_NAME} stopped cleanly."
            return 0
        }
        sleep 1
        elapsed=$((elapsed + 1))
    done

    remaining="$(find_pids)"
    if [ -n "$remaining" ]; then
        echo "Timeout (${STOP_TIMEOUT}s) reached; sending SIGKILL to: $(tr '\n' ' ' <<< "$remaining")"
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            kill -KILL "$pid" 2>/dev/null || true
        done <<< "$remaining"
    fi
}

cmd_restart() {
    local force_rotate=0

    if [ ! -x "$RUNNER_SCRIPT" ]; then
        echo "Error: Runner script '$RUNNER_SCRIPT' is not executable or missing." >&2
        exit 127
    fi

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --rotate)
                force_rotate=1
                shift
                ;;
            --)
                shift
                break
                ;;
            *)
                break
                ;;
        esac
    done

    cmd_stop

    if [ "$force_rotate" -eq 1 ]; then
        echo "Forcing log rotation before restart..."
        "$RUNNER_SCRIPT" --rotate
    else
        echo "Checking log rotation state..."
        "$RUNNER_SCRIPT" --check-rotation
    fi

    mkdir -p "$RF_LOG_DIR"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$RUNNER_SCRIPT" "$@" </dev/null >/dev/null 2>&1 &
    else
        nohup "$RUNNER_SCRIPT" "$@" </dev/null >/dev/null 2>&1 &
    fi

    sleep 1
    cmd_status
}

ACTION="${1:-status}"
shift || true

case "$ACTION" in
    status) cmd_status "$@" ;;
    logs|tail) cmd_logs "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_restart "$@" ;;
    -h|--help|help) usage ;;
    *)
        echo "Error: Unknown action '$ACTION'" >&2
        usage >&2
        exit 1
        ;;
esac
EOF
chmod +x "${HOME}/ctl_rf_link_mcp.sh"
cat << 'EOF' > "${HOME}/run_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
KEEP_LOGS="${RF_LOG_KEEP:-5}"
MAX_LOG_BYTES="${RF_LOG_MAX_BYTES:-1048576}"
CHECK_ROTATION=0
FORCE_ROTATE=0
ROTATE_ONLY=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check-rotation)
            CHECK_ROTATION=1
            shift
            ;;
        --rotate)
            FORCE_ROTATE=1
            ROTATE_ONLY=1
            shift
            ;;
        -h|--help)
            cat << 'USAGE'
Usage: run_rf_link_mcp.sh [--check-rotation|--rotate] [command [args...]]
  --check-rotation   Inspect current log size and which archives would rotate/prune without modifying files.
  --rotate           Force immediate rotation and pruning of the current log, then exit.
USAGE
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Error: Unknown option '$1'" >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"

mkdir -p "$RF_LOG_DIR"

rotate_logs() {
    local current="$1"
    local keep="$2"
    local max_bytes="$3"
    local mode="$4" # dry_run | auto | force

    if [ "$keep" -lt 1 ]; then
        keep=1
    fi

    local size=0
    if [ -f "$current" ]; then
        size="$(wc -c < "$current" 2>/dev/null || echo 0)"
    fi

    local will_rotate=0
    if [ -f "$current" ] && [ "$size" -gt 0 ]; then
        if [ "$mode" = "force" ] || [ "$size" -ge "$max_bytes" ]; then
            will_rotate=1
        fi
    fi

    mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)

    local prune_list=()
    if [ "${#archives[@]}" -gt "$keep" ]; then
        prune_list=("${archives[@]:$keep}")
    fi

    if [ "$mode" = "dry_run" ]; then
        printf 'Log file:      %s\n' "$current"
        printf 'Current size:  %s bytes (threshold: %s bytes, keep: %s)\n' "$size" "$max_bytes" "$keep"
        if [ "$will_rotate" -eq 1 ]; then
            printf 'Action:        WOULD ROTATE -> %s.<timestamp>\n' "$current"
        else
            printf 'Action:        NO ROTATION NEEDED\n'
        fi
        printf 'Archives (%d): %s\n' "${#archives[@]}" "${archives[*]:-<none>}"
        if [ "${#prune_list[@]}" -gt 0 ]; then
            printf 'Would prune:   %s\n' "${prune_list[*]}"
        else
            printf 'Would prune:   <none>\n'
        fi
        return 0
    fi

    if [ "$will_rotate" -eq 1 ]; then
        local stamp archive_path
        stamp="$(date '+%Y%m%dT%H
cat << 'EOF' > "${HOME}/run_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail
cat << 'EOF' > "${HOME}/ctl_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
RUNNER_SCRIPT="${HOME}/run_rf_link_mcp.sh"
STOP_TIMEOUT="${RF_STOP_TIMEOUT:-5}"

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"
BOOT_LOG="${RF_LOG_DIR}/boot.log"

usage() {
    cat << 'USAGE'
Usage: ctl_rf_link_mcp.sh <status|logs|stop|restart> [args...]
  status            Check running rf-link-mcp / wrapper processes and log paths (default)
  logs [tail-args]  Follow the log under RF_LOG_DIR (default: -n 50 -f)
  stop              Send SIGTERM, wait STOP_TIMEOUT seconds, then SIGKILL if still alive
  restart [cmd...]  Stop, run --check-rotation, and start rf-link-mcp detached
USAGE
}

find_pids() {
    local self_pid="$$"
    local parent_pid="${PPID:-0}"
    local pid cmd

    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f "(${MCP_SERVER_NAME}|run_rf_link_mcp\.sh|em_sonify_mcp_server\.py)" 2>/dev/null || true
    else
        for pid in /proc/[0-9]*/cmdline; do
            pid="${pid#/proc/}"
            pid="${pid%/cmdline}"
            [ -r "/proc/${pid}/cmdline" ] || continue
            cmd="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            case "$cmd" in
                *"${MCP_SERVER_NAME}"*|*"run_rf_link_mcp.sh"*|*"em_sonify_mcp_server.py"*)
                    printf '%s\n' "$pid"
                    ;;
            esac
        done
    fi | awk -v s="$self_pid" -v p="$parent_pid" '$1 != s && $1 != p && $1 != ""' | sort -u
}

cmd_status() {
    local pids
    pids="$(find_pids)"

    printf 'Service:  %s\n' "$MCP_SERVER_NAME"
    printf 'Log dir:  %s\n' "$RF_LOG_DIR"
    printf 'Log file: %s\n' "$LOG_FILE"

    if [ -n "$pids" ]; then
        printf 'Status:   RUNNING\n'
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            if [ -r "/proc/${pid}/cmdline" ]; then
                printf '  PID %s: %s\n' "$pid" "$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
            else
                printf '  PID %s\n' "$pid"
            fi
        done <<< "$pids"
    else
        printf 'Status:   STOPPED\n'
    fi

    if [ -f "$LOG_FILE" ]; then
        printf 'Log size: %s bytes\n' "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)"
    fi
}

cmd_logs() {
    mkdir -p "$RF_LOG_DIR"
    touch "$LOG_FILE"
    if [ "$#" -eq 0 ]; then
        set -- -n 50 -f
    fi
    if [ -f "$BOOT_LOG" ]; then
        printf 'Note: boot log also available at %s\n' "$BOOT_LOG" >&2
    fi
    exec tail "$@" "$LOG_FILE"
}

cmd_stop() {
    local pids remaining elapsed=0
    pids="$(find_pids)"

    if [ -z "$pids" ]; then
        echo "${MCP_SERVER_NAME} is not running."
        return 0
    fi

    echo "Sending SIGTERM to: $(tr '\n' ' ' <<< "$pids")"
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        kill -TERM "$pid" 2>/dev/null || true
    done <<< "$pids"

    while [ "$elapsed" -lt "$STOP_TIMEOUT" ]; do
        remaining="$(find_pids)"
        [ -z "$remaining" ] && {
            echo "${MCP_SERVER_NAME} stopped cleanly."
            return 0
        }
        sleep 1
        elapsed=$((elapsed + 1))
    done

    remaining="$(find_pids)"
    if [ -n "$remaining" ]; then
        echo "Timeout (${STOP_TIMEOUT}s) reached; sending SIGKILL to: $(tr '\n' ' ' <<< "$remaining")"
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            kill -KILL "$pid" 2>/dev/null || true
        done <<< "$remaining"
    fi
}

cmd_restart() {
    if [ ! -x "$RUNNER_SCRIPT" ]; then
        echo "Error: Runner script '$RUNNER_SCRIPT' is not executable or missing." >&2
        exit 127
    fi

    cmd_stop

    echo "Checking log rotation state..."
    "$RUNNER_SCRIPT" --check-rotation

    mkdir -p "$RF_LOG_DIR"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$RUNNER_SCRIPT" "$@" </dev/null >/dev/null 2>&1 &
    else
        nohup "$RUNNER_SCRIPT" "$@" </dev/null >/dev/null 2>&1 &
    fi

    sleep 1
    cmd_status
}

ACTION="${1:-status}"
shift || true

case "$ACTION" in
    status) cmd_status "$@" ;;
    logs|tail) cmd_logs "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_restart "$@" ;;
    -h|--help|help) usage ;;
    *)
        echo "Error: Unknown action '$ACTION'" >&2
        usage >&2
        exit 1
        ;;
esac
EOF
chmod +x "${HOME}/ctl_rf_link_mcp.sh"
ENV_FILE="${HOME}/.config/rf_link_mcp.env"
KEEP_LOGS="${RF_LOG_KEEP:-5}"
MAX_LOG_BYTES="${RF_LOG_MAX_BYTES:-1048576}"

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"

mkdir -p "$RF_LOG_DIR"

rotate_logs() {
    local current="$1"
    local keep="$2"
    local max_bytes="$3"

    if [ -f "$current" ]; then
        local size
        size="$(wc -c < "$current" 2>/dev/null || echo 0)"
        if [ "$size" -gt 0 ] && [ "$size" -ge "$max_bytes" ]; then
            local stamp
            stamp="$(date '+%Y%m%dT%H%M%S')"
            mv "$current" "${current}.${stamp}"
        fi
    fi

    # Prune oldest rotated logs beyond KEEP_LOGS (always keep at least 1)
    if [ "$keep" -lt 1 ]; then
        keep=1
    fi

    mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)
    if [ "${#archives[@]}" -gt "$keep" ]; then
        for old_file in "${archives[@]:$keep}"; do
            rm -f "$old_file"
        done
    fi
}

rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES"

if [ "$#" -gt 0 ]; then
    CMD=("$@")
elif command -v "$MCP_SERVER_NAME" >/dev/null 2>&1; then
    CMD=("$MCP_SERVER_NAME")
elif [ -x "${HOME}/em_sonify_mcp_server.py" ]; then
    CMD=(python3 "${HOME}/em_sonify_mcp_server.py")
else
    echo "Error: '$MCP_SERVER_NAME' not found in PATH and no fallback command was passed." >&2
    exit 127
fi

# Note: keep stdout clean for MCP stdio transports; send diagnostic/stderr logs to LOG_FILE
printf '[%s] starting %s (log=%s)\n' "$(date -Iseconds)" "${CMD[*]}" "$LOG_FILE" >> "$LOG_FILE"
exec "${CMD[@]}" 2>>"$LOG_FILE"
EOF
chmod +x "${HOME}/run_rf_link_mcp.sh"
cat << 'EOF' > "${HOME}/run_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
KEEP_LOGS="${RF_LOG_KEEP:-5}"
MAX_LOG_BYTES="${RF_LOG_MAX_BYTES:-1048576}"
CHECK_ROTATION=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check-rotation)
            CHECK_ROTATION=1
            shift
            ;;
        -h|--help)
            cat << 'USAGE'
Usage: run_rf_link_mcp.sh [--check-rotation] [command [args...]]
  --check-rotation   Inspect current log size and which archives would rotate/prune without modifying files.
USAGE
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Error: Unknown option '$1'" >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"

mkdir -p "$RF_LOG_DIR"

rotate_logs() {
    local current="$1"
    local keep="$2"
    local max_bytes="$3"
    local dry_run="$4"

    if [ "$keep" -lt 1 ]; then
        keep=1
    fi

    local size=0
    if [ -f "$current" ]; then
        size="$(wc -c < "$current" 2>/dev/null || echo 0)"
    fi

    local will_rotate=0
    if [ -f "$current" ] && [ "$size" -gt 0 ] && [ "$size" -ge "$max_bytes" ]; then
        will_rotate=1
    fi

    # Collect existing rotated archives sorted newest-first
    mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)

    local prune_list=()
    if [ "${#archives[@]}" -gt "$keep" ]; then
        prune_list=("${archives[@]:$keep}")
    fi

    if [ "$dry_run" -eq 1 ]; then
        printf 'Log file:      %s\n' "$current"
        printf 'Current size:  %s bytes (threshold: %s bytes, keep: %s)\n' "$size" "$max_bytes" "$keep"
        if [ "$will_rotate" -eq 1 ]; then
            printf 'Action:        WOULD ROTATE -> %s.<timestamp>\n' "$current"
        else
            printf 'Action:        NO ROTATION NEEDED\n'
        fi
        printf 'Archives (%d): %s\n' "${#archives[@]}" "${archives[*]:-<none>}"
        if [ "${#prune_list[@]}" -gt 0 ]; then
            printf 'Would prune:   %s\n' "${prune_list[*]}"
        else
            printf 'Would prune:   <none>\n'
        fi
        return 0
    fi

    if [ "$will_rotate" -eq 1 ]; then
        local stamp
        stamp="$(date '+%Y%m%dT%H%M%S')"
        mv "$current" "${current}.${stamp}"
        mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)
        if [ "${#archives[@]}" -gt "$keep" ]; then
            prune_list=("${archives[@]:$keep}")
        else
            prune_list=()
        fi
    fi

    for old_file in "${prune_list[@]:-}"; do
        [ -n "$old_file" ] && rm -f "$old_file"
    done
}

if [ "$CHECK_ROTATION" -eq 1 ]; then
    rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES" 1
    exit 0
fi

rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES" 0

if [ "$#" -gt 0 ]; then
    CMD=("$@")
elif command -v "$MCP_SERVER_NAME" >/dev/null 2>&1; then
    CMD=("$MCP_SERVER_NAME")
elif [ -x "${HOME}/em_sonify_mcp_server.py" ]; then
    CMD=(python3 "${HOME}/em_sonify_mcp_server.py")
else
    echo "Error: '$MCP_SERVER_NAME' not found in PATH and no fallback command was passed." >&2
    exit 127
fi

printf '[%s] starting %s (log=%s)\n' "$(date -Iseconds)" "${CMD[*]}" "$LOG_FILE" >> "$LOG_FILE"
exec "${CMD[@]}" 2>>"$LOG_FILE"
EOF
chmod +x "${HOME}/run_rf_link_mcp.sh"
mkdir -p "${HOME}/.termux/boot"
cat << 'EOF' > "${HOME}/.termux/boot/start_rf_link_mcp.sh"
#!/data/data/com.termux/files/usr/bin/sh
set -eu

export HOME="${HOME:-/data/data/com.termux/files/home}"
export PATH="/data/data/com.termux/files/usr/bin:${PATH}"

if command -v termux-wake-lock >/dev/null 2>&1; then
    termux-wake-lock || true
fi

BOOT_LOG="${HOME}/.local/state/rf_link_mcp/boot.log"
mkdir -p "$(dirname "$BOOT_LOG")"

# Optional: record pre-boot rotation check
"${HOME}/run_rf_link_mcp.sh" --check-rotation >> "$BOOT_LOG" 2>&1 || true

# Launch detached so Termux:Boot completes immediately
if command -v setsid >/dev/null 2>&1; then
    setsid "${HOME}/run_rf_link_mcp.sh" </dev/null >/dev/null 2>&1 &
else
    nohup "${HOME}/run_rf_link_mcp.sh" </dev/null >/dev/null 2>&1 &
fi
EOF
chmod +x "${HOME}/.termux/boot/start_rf_link_mcp.sh"

cat << 'EOF' > "${HOME}/ctl_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
STOP_TIMEOUT="${RF_STOP_TIMEOUT:-5}"

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"
BOOT_LOG="${RF_LOG_DIR}/boot.log"

usage() {
    cat << 'USAGE'
Usage: ctl_rf_link_mcp.sh <status|logs|stop> [args...]
  status          Check running rf-link-mcp / wrapper processes and log paths (default)
  logs [tail-args]  Follow the log under RF_LOG_DIR (default: -n 50 -f)
  stop            Send SIGTERM, wait STOP_TIMEOUT seconds, then SIGKILL if still alive
USAGE
}

find_pids() {
    local self_pid="$$"
    local parent_pid="${PPID:-0}"
    local pid cmd

    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f "(${MCP_SERVER_NAME}|run_rf_link_mcp\.sh|em_sonify_mcp_server\.py)" 2>/dev/null || true
    else
        for pid in /proc/[0-9]*/cmdline; do
            pid="${pid#/proc/}"
            pid="${pid%/cmdline}"
            [ -r "/proc/${pid}/cmdline" ] || continue
            cmd="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            case "$cmd" in
                *"${MCP_SERVER_NAME}"*|*"run_rf_link_mcp.sh"*|*"em_sonify_mcp_server.py"*)
                    printf '%s\n' "$pid"
                    ;;
            esac
        done
    fi | awk -v s="$self_pid" -v p="$parent_pid" '$1 != s && $1 != p && $1 != ""' | sort -u
}

cmd_status() {
    local pids
    pids="$(find_pids)"

    printf 'Service:  %s\n' "$MCP_SERVER_NAME"
    printf 'Log dir:  %s\n' "$RF_LOG_DIR"
    printf 'Log file: %s\n' "$LOG_FILE"

    if [ -n "$pids" ]; then
        printf 'Status:   RUNNING\n'
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            if [ -r "/proc/${pid}/cmdline" ]; then
                printf '  PID %s: %s\n' "$pid" "$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
            else
                printf '  PID %s\n' "$pid"
            fi
        done <<< "$pids"
    else
        printf 'Status:   STOPPED\n'
    fi

    if [ -f "$LOG_FILE" ]; then
        printf 'Log size: %s bytes\n' "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)"
    fi
}

cmd_logs() {
    mkdir -p "$RF_LOG_DIR"
    touch "$LOG_FILE"
    if [ "$#" -eq 0 ]; then
        set -- -n 50 -f
    fi
    if [ -f "$BOOT_LOG" ]; then
        printf 'Note: boot log also available at %s\n' "$BOOT_LOG" >&2
    fi
    exec tail "$@" "$LOG_FILE"
}

cmd_stop() {
    local pids remaining elapsed=0
    pids="$(find_pids)"

    if [ -z "$pids" ]; then
        echo "${MCP_SERVER_NAME} is not running."
        return 0
    fi

    echo "Sending SIGTERM to: $(tr '\n' ' ' <<< "$pids")"
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        kill -TERM "$pid" 2>/dev/null || true
    done <<< "$pids"

    while [ "$elapsed" -lt "$STOP_TIMEOUT" ]; do
        remaining="$(find_pids)"
        [ -z "$remaining" ] && {
            echo "${MCP_SERVER_NAME} stopped cleanly."
            return 0
        }
        sleep 1
        elapsed=$((elapsed + 1))
    done

    remaining="$(find_pids)"
    if [ -n "$remaining" ]; then
        echo "Timeout (${STOP_TIMEOUT}s) reached; sending SIGKILL to: $(tr '\n' ' ' <<< "$remaining")"
        while IFS= read -r pid; do
            [ -z "$pid" ] && continue
            kill -KILL "$pid" 2>/dev/null || true
        done <<< "$remaining"
    fi
}

ACTION="${1:-status}"
shift || true

case "$ACTION" in
    status) cmd_status "$@" ;;
    logs|tail) cmd_logs "$@" ;;
    stop) cmd_stop "$@" ;;
    -h|--help|help) usage ;;
    *)
        echo "Error: Unknown action '$ACTION'" >&2
        usage >&2
        exit 1
        ;;
esac
EOF
chmod +x "${HOME}/ctl_rf_link_mcp.sh"
cat << 'EOF' > "${HOME}/run_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${HOME}/.config/rf_link_mcp.env"
KEEP_LOGS="${RF_LOG_KEEP:-5}"
MAX_LOG_BYTES="${RF_LOG_MAX_BYTES:-1048576}"
CHECK_ROTATION=0
FORCE_ROTATE=0
ROTATE_ONLY=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check-rotation)
            CHECK_ROTATION=1
            shift
            ;;
        --rotate)
            FORCE_ROTATE=1
            ROTATE_ONLY=1
            shift
            ;;
        -h|--help)
            cat << 'USAGE'
Usage: run_rf_link_mcp.sh [--check-rotation|--rotate] [command [args...]]
  --check-rotation   Inspect current log size and which archives would rotate/prune without modifying files.
  --rotate           Force immediate rotation and pruning of the current log, then exit.
USAGE
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Error: Unknown option '$1'" >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

RF_LOG_DIR="${RF_LOG_DIR:-${HOME}/.local/state/rf_link_mcp}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-rf-link-mcp}"
LOG_FILE="${RF_LOG_DIR}/${MCP_SERVER_NAME}.log"

mkdir -p "$RF_LOG_DIR"

rotate_logs() {
    local current="$1"
    local keep="$2"
    local max_bytes="$3"
    local mode="$4" # dry_run | auto | force

    if [ "$keep" -lt 1 ]; then
        keep=1
    fi

    local size=0
    if [ -f "$current" ]; then
        size="$(wc -c < "$current" 2>/dev/null || echo 0)"
    fi

    local will_rotate=0
    if [ -f "$current" ] && [ "$size" -gt 0 ]; then
        if [ "$mode" = "force" ] || [ "$size" -ge "$max_bytes" ]; then
            will_rotate=1
        fi
    fi

    mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)

    local prune_list=()
    if [ "${#archives[@]}" -gt "$keep" ]; then
        prune_list=("${archives[@]:$keep}")
    fi

    if [ "$mode" = "dry_run" ]; then
        printf 'Log file:      %s\n' "$current"
        printf 'Current size:  %s bytes (threshold: %s bytes, keep: %s)\n' "$size" "$max_bytes" "$keep"
        if [ "$will_rotate" -eq 1 ]; then
            printf 'Action:        WOULD ROTATE -> %s.<timestamp>\n' "$current"
        else
            printf 'Action:        NO ROTATION NEEDED\n'
        fi
        printf 'Archives (%d): %s\n' "${#archives[@]}" "${archives[*]:-<none>}"
        if [ "${#prune_list[@]}" -gt 0 ]; then
            printf 'Would prune:   %s\n' "${prune_list[*]}"
        else
            printf 'Would prune:   <none>\n'
        fi
        return 0
    fi

    if [ "$will_rotate" -eq 1 ]; then
        local stamp archive_path
        stamp="$(date '+%Y%m%dT%H%M%S')"
        archive_path="${current}.${stamp}"
        if [ -e "$archive_path" ]; then
            archive_path="${archive_path}.$$"
        fi
        mv "$current" "$archive_path"
        mapfile -t archives < <(ls -1t "${current}".* 2>/dev/null || true)
        if [ "${#archives[@]}" -gt "$keep" ]; then
            prune_list=("${archives[@]:$keep}")
        else
            prune_list=()
        fi
    fi

    for old_file in "${prune_list[@]:-}"; do
        [ -n "$old_file" ] && rm -f "$old_file"
    done
}

if [ "$CHECK_ROTATION" -eq 1 ]; then
    rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES" "dry_run"
    exit 0
fi

if [ "$FORCE_ROTATE" -eq 1 ]; then
    rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES" "force"
    if [ "$ROTATE_ONLY" -eq 1 ]; then
        exit 0
    fi
fi

rotate_logs "$LOG_FILE" "$KEEP_LOGS" "$MAX_LOG_BYTES" "auto"

if [ "$#" -gt 0 ]; then
    CMD=("$@")
elif command -v "$MCP_SERVER_NAME" >/dev/null 2>&1; then
    CMD=("$MCP_SERVER_NAME")
elif [ -x "${HOME}/em_sonify_mcp_server.py" ]; then
    CMD=(python3 "${HOME}/em_sonify_mcp_server.py")
else
    echo "Error: '$MCP_SERVER_NAME' not found in PATH and no fallback command was passed." >&2
    exit 127
fi

printf '[%s] starting %s (log=%s)\n' "$(date -Iseconds)" "${CMD[*]}" "$LOG_FILE" >> "$LOG_FILE"
exec "${CMD[@]}" 2>>"$LOG_FILE"
EOF
chmod +x "${HOME}/run_rf_link_mcp.sh"
