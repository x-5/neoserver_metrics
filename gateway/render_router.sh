#!/bin/sh
# Render a safe, POSIX-compliant NeoServer gateway router script from targets.tsv.
#
# targets.tsv format (TAB-separated, lines starting with # or empty lines ignored):
#   server_name<TAB>slug<TAB>mode<TAB>endpoint<TAB>notes
#
# Security guarantees:
# - Literal single-quote escaping in `case "$1"` (no eval, no globbing, no expansion)
# - Duplicate Server Names are rejected at render time
# - Unknown Server Names ALWAYS exit 2 (never fall back to gateway host metrics)
# - Missing target cache exits 3

set -eu

TARGETS_FILE=""
CACHE_DIR="/var/lib/neoserver-metrics/targets"
OUTPUT_FILE=""
MAX_AGE_SECONDS="${MAX_AGE_SECONDS:-300}"
STRICT_MAX_AGE="${STRICT_MAX_AGE:-0}"
LOG_FILE="${LOG_FILE:-}"

usage() {
    cat >&2 <<'EOF'
Usage: render_router.sh --targets FILE --output FILE [options]
  -t, --targets FILE       Path to targets.tsv registry
  -c, --cache-dir DIR      Directory holding <slug>.json files (default: /var/lib/neoserver-metrics/targets)
  -o, --output FILE        Output path for generated neoserver_metrics executable
  --max-age SECONDS        Staleness warning/strict threshold in seconds (default: 300; 0 disables)
  --strict-max-age 0|1     If 1, exit 4 when sample is older than max-age (default: 0)
  --log-file FILE          Optional log file for staleness warnings (never stdout!)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -t|--targets) TARGETS_FILE="$2"; shift 2 ;;
        -c|--cache-dir) CACHE_DIR="$2"; shift 2 ;;
        -o|--output) OUTPUT_FILE="$2"; shift 2 ;;
        --max-age) MAX_AGE_SECONDS="$2"; shift 2 ;;
        --strict-max-age) STRICT_MAX_AGE="$2"; shift 2 ;;
        --log-file) LOG_FILE="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage; exit 2 ;;
    esac
done

if [ -z "$TARGETS_FILE" ] || [ ! -r "$TARGETS_FILE" ]; then
    printf 'Targets registry file not readable: %s\n' "${TARGETS_FILE:-<empty>}" >&2
    exit 1
fi
if [ -z "$OUTPUT_FILE" ]; then
    printf 'Output file is required (--output).\n' >&2
    exit 1
fi

sh_quote() {
    # Wrap literal string in POSIX single quotes, escaping internal single quotes.
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

TMP_OUT="${OUTPUT_FILE}.tmp.$$"
SEEN_NAMES_FILE="${OUTPUT_FILE}.seen.$$"
cleanup() {
    rm -f "$TMP_OUT" "$SEEN_NAMES_FILE"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$(dirname "$OUTPUT_FILE")"
: > "$SEEN_NAMES_FILE"

Q_CACHE_DIR=$(sh_quote "$CACHE_DIR")
Q_LOG_FILE=$(sh_quote "$LOG_FILE")

cat > "$TMP_OUT" <<EOF
#!/bin/sh
# Auto-generated NeoServer Custom Metrics Gateway Router
# Registry: $TARGETS_FILE
# DO NOT fallback to gateway host metrics on unknown server names.

set -eu

CACHE_DIR=$Q_CACHE_DIR
MAX_AGE_SECONDS=$MAX_AGE_SECONDS
STRICT_MAX_AGE=$STRICT_MAX_AGE
LOG_FILE=$Q_LOG_FILE

SERVER_NAME="\${1-}"
TARGET_SLUG=""

case "\$SERVER_NAME" in
EOF

TAB=$(printf '\t')
LINE_NO=0
ROUTE_COUNT=0

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    LINE_NO=$((LINE_NO + 1))
    # Strip trailing CR if edited on Windows
    line=$(printf '%s' "$raw_line" | tr -d '\r')
    case "$line" in
        ''|'#'*) continue ;;
    esac

    # Split strictly by TAB
    sname=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
    slug=$(printf '%s' "$line" | awk -F'\t' '{print $2}')

    if [ -z "$sname" ] || [ -z "$slug" ]; then
        printf 'Invalid entry at %s:%d (missing server_name or slug)\n' "$TARGETS_FILE" "$LINE_NO" >&2
        exit 1
    fi

    # Validate slug charset (safe filename only)
    case "$slug" in
        *[!a-zA-Z0-9._-]*|.*|*/*)
            printf 'Unsafe slug %s at %s:%d (allowed: [a-zA-Z0-9._-], no leading dot)\n' "$slug" "$TARGETS_FILE" "$LINE_NO" >&2
            exit 1 ;;
    esac

    # Enforce unique NeoServer Server Names per gateway
    if grep -Fqx -- "$sname" "$SEEN_NAMES_FILE" 2>/dev/null; then
        printf 'Duplicate Server Name "%s" at %s:%d (names must be unique per gateway)\n' "$sname" "$TARGETS_FILE" "$LINE_NO" >&2
        exit 1
    fi
    printf '%s\n' "$sname" >> "$SEEN_NAMES_FILE"

    Q_NAME=$(sh_quote "$sname")
    Q_SLUG=$(sh_quote "$slug")
    printf '    %s) TARGET_SLUG=%s ;;\n' "$Q_NAME" "$Q_SLUG" >> "$TMP_OUT"
    ROUTE_COUNT=$((ROUTE_COUNT + 1))
done < "$TARGETS_FILE"

cat >> "$TMP_OUT" <<'EOF'
    *)
        printf '%s\n' "Unknown metrics target: $SERVER_NAME" >&2
        exit 2
        ;;
esac

TARGET_FILE="$CACHE_DIR/${TARGET_SLUG}.json"

if [ ! -r "$TARGET_FILE" ]; then
    printf '%s\n' "Metrics cache unavailable for target: $SERVER_NAME ($TARGET_FILE)" >&2
    exit 3
fi

if [ "$MAX_AGE_SECONDS" -gt 0 ] 2>/dev/null; then
    NOW_EPOCH=$(date +%s 2>/dev/null || echo 0)
    # Portable file mtime check via awk/stat/python fallback without polluting stdout
    FILE_MTIME=$(stat -c %Y "$TARGET_FILE" 2>/dev/null || stat -f %m "$TARGET_FILE" 2>/dev/null || echo 0)
    if [ "$NOW_EPOCH" -gt 0 ] && [ "$FILE_MTIME" -gt 0 ]; then
        AGE=$((NOW_EPOCH - FILE_MTIME))
        if [ "$AGE" -gt "$MAX_AGE_SECONDS" ]; then
            if [ -n "$LOG_FILE" ]; then
                printf '%s WARN stale sample target=%s age=%ss limit=%ss\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo now)" "$SERVER_NAME" "$AGE" "$MAX_AGE_SECONDS" >> "$LOG_FILE" 2>/dev/null || true
            fi
            if [ "$STRICT_MAX_AGE" = "1" ]; then
                printf '%s\n' "Stale metrics sample for target: $SERVER_NAME (age=${AGE}s > ${MAX_AGE_SECONDS}s)" >&2
                exit 4
            fi
        fi
    fi
fi

exec cat "$TARGET_FILE"
EOF

chmod 0755 "$TMP_OUT"
mv -f "$TMP_OUT" "$OUTPUT_FILE"
printf 'Rendered gateway router (%d targets) -> %s\n' "$ROUTE_COUNT" "$OUTPUT_FILE" >&2
