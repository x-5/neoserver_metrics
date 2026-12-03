#!/bin/sh
# Render a safe, POSIX-compliant NeoServer gateway router script.
#
# Default mode (hot-lookup / dynamic):
#   Installs a fixed `neoserver_metrics` POSIX script that reads `targets.tsv`
#   at runtime via `ENVIRON` + `awk -F'\t'`. Adding, renaming, or removing
#   targets in `targets.tsv` takes effect IMMEDIATELY with zero re-render.
#
# targets.tsv format (TAB-separated, lines starting with # or empty lines ignored):
#   server_name<TAB>slug<TAB>mode<TAB>endpoint<TAB>notes
#
# Security guarantees:
# - Exact byte-for-byte literal match via ENVIRON["NSM_TARGET"] (no eval,
#   no regex, no backslash unescaping, immune to quotes/spaces/$/globs/CJK)
# - Duplicate Server Names are rejected at install time AND at runtime (exit 5)
# - Unsafe slugs (path traversal / invalid chars) rejected at install & runtime (exit 5)
# - Unknown Server Names ALWAYS exit 2 (never fall back to gateway host metrics)
# - Missing target cache exits 3

set -eu

TARGETS_FILE=""
CACHE_DIR="/var/lib/neoserver-metrics/targets"
OUTPUT_FILE=""
MAX_AGE_SECONDS="${MAX_AGE_SECONDS:-300}"
STRICT_MAX_AGE="${STRICT_MAX_AGE:-0}"
LOG_FILE="${LOG_FILE:-}"
STATIC_MODE=0

usage() {
    cat >&2 <<'EOF'
Usage: render_router.sh --targets FILE --output FILE [options]
  -t, --targets FILE       Path to targets.tsv registry
  -c, --cache-dir DIR      Directory holding <slug>.json files (default: /var/lib/neoserver-metrics/targets)
  -o, --output FILE        Output path for generated neoserver_metrics executable
  --max-age SECONDS        Staleness warning/strict threshold in seconds (default: 300; 0 disables)
  --strict-max-age 0|1     If 1, exit 4 when sample is older than max-age (default: 0)
  --log-file FILE          Optional log file for staleness warnings (never stdout!)
  --static                 Optional: bake static `case "$1"` rules instead of runtime hot-lookup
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
        --static) STATIC_MODE=1; shift ;;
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

# Always validate targets.tsv upfront so errors are caught immediately
LINE_NO=0
ROUTE_COUNT=0
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    LINE_NO=$((LINE_NO + 1))
    line=$(printf '%s' "$raw_line" | tr -d '\r')
    case "$line" in
        ''|'#'*) continue ;;
    esac

    sname=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
    slug=$(printf '%s' "$line" | awk -F'\t' '{print $2}')

    if [ -z "$sname" ] || [ -z "$slug" ]; then
        printf 'Invalid entry at %s:%d (missing server_name or slug)\n' "$TARGETS_FILE" "$LINE_NO" >&2
        exit 1
    fi

    case "$slug" in
        *[!a-zA-Z0-9._-]*|.*|*/*)
            printf 'Unsafe slug %s at %s:%d (allowed: [a-zA-Z0-9._-], no leading dot)\n' "$slug" "$TARGETS_FILE" "$LINE_NO" >&2
            exit 1 ;;
    esac

    if grep -Fqx -- "$sname" "$SEEN_NAMES_FILE" 2>/dev/null; then
        printf 'Duplicate Server Name "%s" at %s:%d (names must be unique per gateway)\n' "$sname" "$TARGETS_FILE" "$LINE_NO" >&2
        exit 1
    fi
    printf '%s\n' "$sname" >> "$SEEN_NAMES_FILE"
    ROUTE_COUNT=$((ROUTE_COUNT + 1))
done < "$TARGETS_FILE"

Q_TARGETS_FILE=$(sh_quote "$TARGETS_FILE")
Q_CACHE_DIR=$(sh_quote "$CACHE_DIR")
Q_LOG_FILE=$(sh_quote "$LOG_FILE")

if [ "$STATIC_MODE" = "1" ]; then
    cat > "$TMP_OUT" <<EOF
#!/bin/sh
# Auto-generated NeoServer Custom Metrics Gateway Router (Static Case Mode)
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
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        line=$(printf '%s' "$raw_line" | tr -d '\r')
        case "$line" in
            ''|'#'*) continue ;;
        esac
        sname=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
        slug=$(printf '%s' "$line" | awk -F'\t' '{print $2}')
        printf '    %s) TARGET_SLUG=%s ;;\n' "$(sh_quote "$sname")" "$(sh_quote "$slug")" >> "$TMP_OUT"
    done < "$TARGETS_FILE"
    cat >> "$TMP_OUT" <<'EOF'
    *)
        printf '%s\n' "Unknown metrics target: $SERVER_NAME" >&2
        exit 2
        ;;
esac
EOF
else
    # Default: Hot-Lookup Runtime Router (zero re-render on targets.tsv edits!)
    cat > "$TMP_OUT" <<EOF
#!/bin/sh
# NeoServer Custom Metrics Gateway Router (Hot-Lookup Mode)
# Reads $TARGETS_FILE live on every invocation — no re-render needed when targets change.
# DO NOT fallback to gateway host metrics on unknown server names.

set -eu

TARGETS_FILE=$Q_TARGETS_FILE
CACHE_DIR=$Q_CACHE_DIR
MAX_AGE_SECONDS=$MAX_AGE_SECONDS
STRICT_MAX_AGE=$STRICT_MAX_AGE
LOG_FILE=$Q_LOG_FILE

SERVER_NAME="\${1-}"

if [ ! -r "\$TARGETS_FILE" ]; then
    printf '%s\n' "Gateway targets registry unreadable: \$TARGETS_FILE" >&2
    exit 5
fi

if [ -z "\$SERVER_NAME" ]; then
    printf '%s\n' "Unknown metrics target: (empty)" >&2
    exit 2
fi

# Literal byte-for-byte lookup via ENVIRON (immune to backslash escapes, quotes, globs, and eval)
TARGET_SLUG=\$(NSM_TARGET="\$SERVER_NAME" awk -F'\t' '
BEGIN {
    want = ENVIRON["NSM_TARGET"]
    found = ""
    matches = 0
}
{
    sub(/\r\$/, "")
    if (\$0 == "" || substr(\$0, 1, 1) == "#") next
    if (\$1 == want) {
        matches++
        found = \$2
    }
}
END {
    if (matches == 1) {
        print found
    } else if (matches > 1) {
        print "__NSM_DUP__"
    }
}' "\$TARGETS_FILE")

if [ "\$TARGET_SLUG" = "__NSM_DUP__" ]; then
    printf '%s\n' "Duplicate metrics target in registry: \$SERVER_NAME" >&2
    exit 5
fi

if [ -z "\$TARGET_SLUG" ]; then
    printf '%s\n' "Unknown metrics target: \$SERVER_NAME" >&2
    exit 2
fi

# Reject unsafe slugs (prevent path traversal even if targets.tsv was edited manually)
case "\$TARGET_SLUG" in
    *[!a-zA-Z0-9._-]*|.*|*/*)
        printf '%s\n' "Unsafe slug for metrics target: \$SERVER_NAME" >&2
        exit 5
        ;;
esac
EOF
fi

cat >> "$TMP_OUT" <<'EOF'

TARGET_FILE="$CACHE_DIR/${TARGET_SLUG}.json"

if [ ! -r "$TARGET_FILE" ]; then
    printf '%s\n' "Metrics cache unavailable for target: $SERVER_NAME ($TARGET_FILE)" >&2
    exit 3
fi

if [ "$MAX_AGE_SECONDS" -gt 0 ] 2>/dev/null; then
    NOW_EPOCH=$(date +%s 2>/dev/null || echo 0)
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
if [ "$STATIC_MODE" = "1" ]; then
    printf 'Rendered static gateway router (%d targets) -> %s\n' "$ROUTE_COUNT" "$OUTPUT_FILE" >&2
else
    printf 'Installed hot-lookup gateway router (%d registered targets in %s) -> %s\n' "$ROUTE_COUNT" "$TARGETS_FILE" "$OUTPUT_FILE" >&2
fi
