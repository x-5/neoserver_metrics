#!/bin/sh
# Portable POSIX collector scheduler wrapper for cron (sub-minute sampling)
# or standalone background daemon mode (BusyBox / OpenWrt / ASUSWRT-Merlin / NAS).
#
# Usage:
#   Cron mode (runs N ticks within ~55s window, guarded by lockdir):
#     collect-loop.sh --mode cron --interval 15 --lock-dir /tmp/nsm.lock -- <collector cmd...>
#   Daemon mode (runs indefinitely with PID file + clean signal trap):
#     collect-loop.sh --mode daemon --interval 10 --pid-file /tmp/nsm.pid -- <collector cmd...>

set -eu

MODE="daemon"
INTERVAL=10
WINDOW_SECONDS=55
PID_FILE="/tmp/neoserver-metrics-collector.pid"
LOCK_DIR="/tmp/neoserver-metrics-collector.lock"
LOG_FILE="/tmp/neoserver-metrics-collector.log"

while [ $# -gt 0 ]; do
    case "$1" in
        --mode) MODE="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --window) WINDOW_SECONDS="$2"; shift 2 ;;
        --pid-file) PID_FILE="$2"; shift 2 ;;
        --lock-dir) LOCK_DIR="$2"; shift 2 ;;
        --log-file) LOG_FILE="$2"; shift 2 ;;
        --) shift; break ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
    esac
done

if [ $# -eq 0 ]; then
    printf 'Missing collector command after --\n' >&2
    exit 2
fi

if [ "$INTERVAL" -lt 1 ] 2>/dev/null; then
    INTERVAL=5
fi

if [ "$MODE" = "cron" ]; then
    # Atomic mkdir lock to prevent overlapping cron runs
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        exit 0
    fi
    cleanup_cron() {
        rmdir "$LOCK_DIR" 2>/dev/null || true
    }
    trap cleanup_cron EXIT HUP INT TERM

    START_TS=$(date +%s)
    while :; do
        "$@" >> "$LOG_FILE" 2>&1 || true
        NOW_TS=$(date +%s)
        ELAPSED=$((NOW_TS - START_TS))
        if [ $((ELAPSED + INTERVAL)) -ge "$WINDOW_SECONDS" ]; then
            break
        fi
        sleep "$INTERVAL"
    done
    exit 0
fi

# Daemon mode
if [ -r "$PID_FILE" ]; then
    OLD_PID=$(cat "$PID_FILE" 2>/dev/null || true)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        printf 'Collector daemon already running (PID %s)\n' "$OLD_PID" >&2
        exit 0
    fi
fi

printf '%s\n' "$$" > "$PID_FILE"
cleanup_daemon() {
    rm -f "$PID_FILE"
    exit 0
}
trap cleanup_daemon EXIT HUP INT TERM

while :; do
    "$@" >> "$LOG_FILE" 2>&1 || true
    sleep "$INTERVAL"
done
