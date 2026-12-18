cat << 'EOF' > "${HOME}/run_rf_link_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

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
