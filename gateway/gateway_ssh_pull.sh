#!/bin/sh
# NeoServer Custom Metrics Gateway - Agentless SSH Pull Aggregator
# Reads targets.tsv, pulls metrics from entries with mode=ssh_pull,
# validates JSON v1 if validator is available, and atomically updates <cache_dir>/<slug>.json.

set -eu

TARGETS_FILE=""
CACHE_DIR="/var/lib/neoserver-metrics/targets"
COLLECTOR_SCRIPT=""
VALIDATOR_SCRIPT=""
SSH_TIMEOUT="${SSH_TIMEOUT:-6}"
SSH_KEY="${SSH_KEY:-}"

usage() {
    cat >&2 <<'EOF'
Usage: gateway_ssh_pull.sh --targets FILE --collector FILE [options]
  -t, --targets FILE       Path to targets.tsv
  -c, --cache-dir DIR      Target JSON cache directory
  --collector FILE         Path to local collect_posix.sh to stream over SSH
  --validator FILE         Optional validate_metrics.py path
  --ssh-timeout SECONDS    SSH ConnectTimeout (default: 6)
  --ssh-key FILE           Optional SSH private key path (-i)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -t|--targets) TARGETS_FILE="$2"; shift 2 ;;
        -c|--cache-dir) CACHE_DIR="$2"; shift 2 ;;
        --collector) COLLECTOR_SCRIPT="$2"; shift 2 ;;
        --validator) VALIDATOR_SCRIPT="$2"; shift 2 ;;
        --ssh-timeout) SSH_TIMEOUT="$2"; shift 2 ;;
        --ssh-key) SSH_KEY="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage; exit 2 ;;
    esac
done

if [ -z "$TARGETS_FILE" ] || [ ! -r "$TARGETS_FILE" ]; then
    printf 'Targets file not readable: %s\n' "${TARGETS_FILE:-<empty>}" >&2
    exit 1
fi
if [ -z "$COLLECTOR_SCRIPT" ] || [ ! -r "$COLLECTOR_SCRIPT" ]; then
    printf 'Collector script not readable: %s\n' "${COLLECTOR_SCRIPT:-<empty>}" >&2
    exit 1
fi

mkdir -p "$CACHE_DIR"

FAILURES=0

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line=$(printf '%s' "$raw_line" | tr -d '\r')
    case "$line" in
        ''|'#'*) continue ;;
    esac

    sname=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
    slug=$(printf '%s' "$line" | awk -F'\t' '{print $2}')
    mode=$(printf '%s' "$line" | awk -F'\t' '{print $3}')
    endpoint=$(printf '%s' "$line" | awk -F'\t' '{print $4}')

    [ "$mode" = "ssh_pull" ] || continue
    if [ -z "$slug" ] || [ -z "$endpoint" ]; then
        printf '[ssh-pull] skipping invalid entry for %s\n' "$sname" >&2
        continue
    fi

    STAGE="$CACHE_DIR/.${slug}.json.tmp.$$"
    TARGET="$CACHE_DIR/${slug}.json"
    REMOTE_STATE="/tmp/neoserver-pull-${slug}"

    # Build safe SSH invocation
    if [ -n "$SSH_KEY" ]; then
        if ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -i "$SSH_KEY" "$endpoint" \
            "sh -s -- -s '$REMOTE_STATE' -o -" < "$COLLECTOR_SCRIPT" > "$STAGE" 2>/dev/null; then
            PULL_OK=1
        else
            PULL_OK=0
        fi
    else
        if ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" "$endpoint" \
            "sh -s -- -s '$REMOTE_STATE' -o -" < "$COLLECTOR_SCRIPT" > "$STAGE" 2>/dev/null; then
            PULL_OK=1
        else
            PULL_OK=0
        fi
    fi

    if [ "$PULL_OK" != "1" ]; then
        printf '[ssh-pull] FAILED connecting/collecting target=%s endpoint=%s\n' "$sname" "$endpoint" >&2
        rm -f "$STAGE"
        FAILURES=$((FAILURES + 1))
        continue
    fi

    BYTES=$(wc -c < "$STAGE" | awk '{print $1}')
    if [ "$BYTES" -le 2 ] || [ "$BYTES" -gt 2097152 ]; then
        printf '[ssh-pull] REJECTED target=%s invalid payload size=%s\n' "$sname" "$BYTES" >&2
        rm -f "$STAGE"
        FAILURES=$((FAILURES + 1))
        continue
    fi

    if [ -n "$VALIDATOR_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
        if ! python3 "$VALIDATOR_SCRIPT" "$STAGE" >/dev/null 2>&1; then
            printf '[ssh-pull] REJECTED target=%s schema validation failed\n' "$sname" >&2
            rm -f "$STAGE"
            FAILURES=$((FAILURES + 1))
            continue
        fi
    fi

    chmod 0644 "$STAGE" 2>/dev/null || true
    mv -f "$STAGE" "$TARGET"
done < "$TARGETS_FILE"

if [ "$FAILURES" -gt 0 ]; then
    exit 1
fi
exit 0
