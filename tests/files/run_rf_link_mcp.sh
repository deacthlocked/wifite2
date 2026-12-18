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
