#!/bin/sh
# NeoServer Custom Metrics - Zero-Dependency POSIX sh + awk Collector
# Compatible with GNU Linux, Alpine/BusyBox, OpenWrt, ASUSWRT-Merlin, Synology NAS.
# Protocol: NeoServer Custom Metrics JSON v1

set -eu

OUTPUT_FILE=""
STATE_DIR="${NEOSERVER_STATE_DIR:-/tmp/neoserver-metrics-state}"
FIRST_SAMPLE_DELAY="${NEOSERVER_FIRST_SAMPLE_DELAY:-1}"
EXCLUDE_FSTYPES="${NEOSERVER_EXCLUDE_FSTYPES:-tmpfs devtmpfs proc sysfs cgroup cgroup2 devpts mqueue hugetlbfs pstore debugfs tracefs securityfs configfs fusectl binfmt_misc autofs ramfs squashfs nsfs}"
EXCLUDE_IFACES="${NEOSERVER_EXCLUDE_IFACES:-lo}"
INCLUDE_PROTOCOLS="${NEOSERVER_INCLUDE_PROTOCOLS:-1}"
INCLUDE_DISK_IO="${NEOSERVER_INCLUDE_DISK_IO:-1}"
CUSTOM_HOSTNAME="${NEOSERVER_HOSTNAME:-}"
CUSTOM_OS="${NEOSERVER_OS:-}"
VALIDATOR_CMD="${NEOSERVER_VALIDATOR_CMD:-}"

usage() {
    cat >&2 <<'EOF'
Usage: collect_posix.sh [options]
  -o, --output FILE        Write atomically to FILE (default: stdout)
  -s, --state-dir DIR      Directory for delta snapshot state
  -d, --delay SECONDS      First-run sampling delay when no prev snapshot exists (default: 1)
  --hostname NAME          Override JSON hostname display value
  --os STRING              Override JSON os display value
  --no-protocols           Omit protocols section
  --no-disk-io             Omit disk io section
  --validator CMD          Optional command to validate temp JSON before atomic mv
  -h, --help               Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o|--output)
            OUTPUT_FILE="$2"; shift 2 ;;
        -s|--state-dir)
            STATE_DIR="$2"; shift 2 ;;
        -d|--delay)
            FIRST_SAMPLE_DELAY="$2"; shift 2 ;;
        --hostname)
            CUSTOM_HOSTNAME="$2"; shift 2 ;;
        --os)
            CUSTOM_OS="$2"; shift 2 ;;
        --no-protocols)
            INCLUDE_PROTOCOLS=0; shift ;;
        --no-disk-io)
            INCLUDE_DISK_IO=0; shift ;;
        --validator)
            VALIDATOR_CMD="$2"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage
            exit 2 ;;
    esac
done

mkdir -p "$STATE_DIR"

PREV_META="$STATE_DIR/meta.prev"
PREV_STAT="$STATE_DIR/stat.prev"
PREV_NET="$STATE_DIR/net.prev"
PREV_DISK="$STATE_DIR/disk.prev"
LAST_TS_FILE="$STATE_DIR/last_ts"

# Ensure /proc is available (Linux / BusyBox / OpenWrt / NAS)
if [ ! -r /proc/stat ] || [ ! -r /proc/meminfo ]; then
    printf 'collect_posix.sh requires Linux /proc filesystem (/proc/stat, /proc/meminfo).\n' >&2
    exit 1
fi

read_uptime_sec() {
    awk '{print $1}' /proc/uptime 2>/dev/null || echo "0"
}

save_snapshot() {
    _up="$1"
    printf '%s\n' "$_up" > "$PREV_META.tmp.$$" && mv -f "$PREV_META.tmp.$$" "$PREV_META"
    cp /proc/stat "$PREV_STAT.tmp.$$" && mv -f "$PREV_STAT.tmp.$$" "$PREV_STAT"
    if [ -r /proc/net/dev ]; then
        cp /proc/net/dev "$PREV_NET.tmp.$$" && mv -f "$PREV_NET.tmp.$$" "$PREV_NET"
    fi
    if [ -r /proc/diskstats ]; then
        cp /proc/diskstats "$PREV_DISK.tmp.$$" && mv -f "$PREV_DISK.tmp.$$" "$PREV_DISK"
    fi
}

# If no prior snapshot exists, take an initial snapshot and pause briefly
# so even the very first NeoServer refresh displays accurate CPU and network rates.
if [ ! -r "$PREV_META" ] || [ ! -r "$PREV_STAT" ]; then
    INIT_UP=$(read_uptime_sec)
    save_snapshot "$INIT_UP"
    if [ "$FIRST_SAMPLE_DELAY" != "0" ]; then
        sleep "$FIRST_SAMPLE_DELAY" 2>/dev/null || sleep 1
    fi
fi

PREV_UPTIME=$(cat "$PREV_META" 2>/dev/null || echo "0")
CURR_UPTIME=$(read_uptime_sec)
NOW_EPOCH=$(date +%s)

# Monotonic timestamp guard (prevents older sample drops in iOS history chart)
PREV_TS=""
if [ -r "$LAST_TS_FILE" ]; then
    PREV_TS=$(cat "$LAST_TS_FILE" 2>/dev/null || true)
fi

SAMPLE_TS=$(awk -v now="$NOW_EPOCH" -v up="$CURR_UPTIME" -v prev="$PREV_TS" '
BEGIN {
    frac = up - int(up)
    if (frac < 0 || frac >= 1) frac = 0
    ts = now + frac
    if (prev != "" && (prev + 0) > 0 && ts <= (prev + 0)) {
        ts = (prev + 0) + 0.001
    }
    if (ts <= 0) ts = 1
    printf "%.3f\n", ts
}')

# Hostname detection
if [ -n "$CUSTOM_HOSTNAME" ]; then
    HOST_VAL="$CUSTOM_HOSTNAME"
else
    HOST_VAL=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || uname -n 2>/dev/null || echo "linux-host")
fi
[ -n "$HOST_VAL" ] || HOST_VAL="linux-host"

# OS detection (OpenWrt, ASUSWRT, os-release, uname fallback)
if [ -n "$CUSTOM_OS" ]; then
    OS_VAL="$CUSTOM_OS"
elif [ -r /etc/os-release ]; then
    OS_VAL=$(awk -F= '/^PRETTY_NAME=/ {val=$2; gsub(/^["'\'']|["'\'']$/, "", val); print val; exit}' /etc/os-release)
    if [ -z "$OS_VAL" ]; then
        OS_VAL=$(awk -F= '/^NAME=/ {val=$2; gsub(/^["'\'']|["'\'']$/, "", val); print val; exit}' /etc/os-release)
    fi
elif [ -r /etc/openwrt_release ]; then
    OS_VAL=$(awk -F= '/^DISTRIB_DESCRIPTION=/ {val=$2; gsub(/^["'\'']|["'\'']$/, "", val); print val; exit}' /etc/openwrt_release)
else
    OS_VAL=""
fi
if [ -z "$OS_VAL" ]; then
    OS_VAL=$(uname -sr 2>/dev/null || echo "Linux")
fi

# CPU model detection
CPU_MODEL=$(awk -F: '
/^(model name|Hardware|Processor|cpu model)[ \t]*:/ {
    val=$2
    sub(/^[ \t]+/, "", val)
    sub(/[ \t]+$/, "", val)
    if (val != "") { print val; exit }
}' /proc/cpuinfo 2>/dev/null || true)

# CPU temperature detection (strictly omit if no real sensor reading > 0)
CPU_TEMP=""
for _tz in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp1_input; do
    if [ -r "$_tz" ]; then
        _raw=$(cat "$_tz" 2>/dev/null || true)
        _val=$(awk -v r="$_raw" '
        BEGIN {
            if (r ~ /^-?[0-9]+$/) {
                v = r + 0
                if (v >= 1000) v = v / 1000.0
                if (v > 0 && v <= 1000) printf "%.1f", v
            }
        }')
        if [ -n "$_val" ]; then
            CPU_TEMP="$_val"
            break
        fi
    fi
done

# Capture current /proc snapshots into temp files so all sections are consistent
WORK_DIR="$STATE_DIR/work.$$"
mkdir -p "$WORK_DIR"
cleanup_work() {
    rm -rf "$WORK_DIR"
}
trap cleanup_work EXIT HUP INT TERM

cp /proc/stat "$WORK_DIR/stat.curr"
cp /proc/meminfo "$WORK_DIR/meminfo.curr"
if [ -r /proc/loadavg ]; then
    cp /proc/loadavg "$WORK_DIR/loadavg.curr"
else
    : > "$WORK_DIR/loadavg.curr"
fi
if [ -r /proc/net/dev ]; then
    cp /proc/net/dev "$WORK_DIR/net.curr"
else
    : > "$WORK_DIR/net.curr"
fi
if [ -r /proc/net/route ]; then
    cp /proc/net/route "$WORK_DIR/route.curr"
else
    : > "$WORK_DIR/route.curr"
fi
if [ -r /proc/mounts ]; then
    cp /proc/mounts "$WORK_DIR/mounts.curr"
else
    : > "$WORK_DIR/mounts.curr"
fi
if [ -r /proc/diskstats ]; then
    cp /proc/diskstats "$WORK_DIR/disk.curr"
else
    : > "$WORK_DIR/disk.curr"
fi
if [ "$INCLUDE_PROTOCOLS" = "1" ] && [ -r /proc/net/snmp ]; then
    cp /proc/net/snmp "$WORK_DIR/snmp.curr"
else
    : > "$WORK_DIR/snmp.curr"
fi

# Collect POSIX df -P -k (1024-byte blocks)
df -P -k 2>/dev/null > "$WORK_DIR/df.curr" || : > "$WORK_DIR/df.curr"

# Ensure prev files exist for awk inputs
[ -r "$PREV_NET" ] || : > "$WORK_DIR/net.prev.empty"
NET_PREV_FILE="$PREV_NET"
[ -r "$NET_PREV_FILE" ] || NET_PREV_FILE="$WORK_DIR/net.prev.empty"

[ -r "$PREV_DISK" ] || : > "$WORK_DIR/disk.prev.empty"
DISK_PREV_FILE="$PREV_DISK"
[ -r "$DISK_PREV_FILE" ] || DISK_PREV_FILE="$WORK_DIR/disk.prev.empty"

BUNDLE_FILE="$WORK_DIR/bundle.txt"
{
    printf '__SEC__PREV_STAT\n'
    cat "$PREV_STAT"
    printf '__SEC__CURR_STAT\n'
    cat "$WORK_DIR/stat.curr"
    printf '__SEC__MEMINFO\n'
    cat "$WORK_DIR/meminfo.curr"
    printf '__SEC__LOADAVG\n'
    cat "$WORK_DIR/loadavg.curr"
    printf '__SEC__MOUNTS\n'
    cat "$WORK_DIR/mounts.curr"
    printf '__SEC__PREV_DISK\n'
    cat "$DISK_PREV_FILE"
    printf '__SEC__CURR_DISK\n'
    cat "$WORK_DIR/disk.curr"
    printf '__SEC__DF\n'
    cat "$WORK_DIR/df.curr"
    printf '__SEC__PREV_NET\n'
    cat "$NET_PREV_FILE"
    printf '__SEC__CURR_NET\n'
    cat "$WORK_DIR/net.curr"
    printf '__SEC__ROUTE\n'
    cat "$WORK_DIR/route.curr"
    printf '__SEC__SNMP\n'
    cat "$WORK_DIR/snmp.curr"
} > "$BUNDLE_FILE"

JSON_TMP="$WORK_DIR/payload.json"

awk \
    -v sample_ts="$SAMPLE_TS" \
    -v host_val="$HOST_VAL" \
    -v os_val="$OS_VAL" \
    -v uptime_curr="$CURR_UPTIME" \
    -v uptime_prev="$PREV_UPTIME" \
    -v cpu_model="$CPU_MODEL" \
    -v cpu_temp="$CPU_TEMP" \
    -v exclude_fstypes="$EXCLUDE_FSTYPES" \
    -v exclude_ifaces="$EXCLUDE_IFACES" \
    -v include_disk_io="$INCLUDE_DISK_IO" \
    -v include_protocols="$INCLUDE_PROTOCOLS" \
    '
function jesc(s) {
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    gsub(/\r/, "\\r", s)
    gsub(/\n/, "\\n", s)
    gsub(/\t/, "\\t", s)
    return s
}

function clamp(v, lo, hi) {
    if (v < lo) return lo
    if (v > hi) return hi
    return v
}

function floor_int(v) {
    if (v <= 0) return 0
    return int(v)
}

function split_set(str, arr,    n, i, tmp) {
    n = split(str, tmp, /[ \t]+/)
    for (i = 1; i <= n; i++) {
        if (tmp[i] != "") arr[tmp[i]] = 1
    }
}

function parse_cpu_line(tag, store) {
    store[tag, "u"]  = $2 + 0
    store[tag, "n"]  = $3 + 0
    store[tag, "s"]  = $4 + 0
    store[tag, "id"] = $5 + 0
    store[tag, "io"] = (NF >= 6 ? $6 + 0 : 0)
    store[tag, "ir"] = (NF >= 7 ? $7 + 0 : 0)
    store[tag, "si"] = (NF >= 8 ? $8 + 0 : 0)
    store[tag, "st"] = (NF >= 9 ? $9 + 0 : 0)
    store[tag, "gu"] = (NF >= 10 ? $10 + 0 : 0)
    store[tag, "gn"] = (NF >= 11 ? $11 + 0 : 0)
}

function emit_cpu_metrics(tag,    du, dn, ds, did, dio, dir, dsi, dst, dgu, dgn, dtot, busy) {
    du  = cstat[tag, "u"]  - pstat[tag, "u"]
    dn  = cstat[tag, "n"]  - pstat[tag, "n"]
    ds  = cstat[tag, "s"]  - pstat[tag, "s"]
    did = cstat[tag, "id"] - pstat[tag, "id"]
    dio = cstat[tag, "io"] - pstat[tag, "io"]
    dir = cstat[tag, "ir"] - pstat[tag, "ir"]
    dsi = cstat[tag, "si"] - pstat[tag, "si"]
    dst = cstat[tag, "st"] - pstat[tag, "st"]
    dgu = cstat[tag, "gu"] - pstat[tag, "gu"]
    dgn = cstat[tag, "gn"] - pstat[tag, "gn"]

    if (du < 0) du = 0; if (dn < 0) dn = 0; if (ds < 0) ds = 0
    if (did < 0) did = 0; if (dio < 0) dio = 0; if (dir < 0) dir = 0
    if (dsi < 0) dsi = 0; if (dst < 0) dst = 0; if (dgu < 0) dgu = 0
    if (dgn < 0) dgn = 0

    dtot = du + dn + ds + did + dio + dir + dsi + dst
    if (dtot <= 0) {
        return "\"usagePercent\":0,\"userPercent\":0,\"systemPercent\":0,\"nicePercent\":0,\"idlePercent\":100,\"iowaitPercent\":0,\"irqPercent\":0,\"softirqPercent\":0,\"stealPercent\":0"
    }
    busy = dtot - did - dio
    if (busy < 0) busy = 0
    return sprintf("\"usagePercent\":%.2f,\"userPercent\":%.2f,\"systemPercent\":%.2f,\"nicePercent\":%.2f,\"idlePercent\":%.2f,\"iowaitPercent\":%.2f,\"irqPercent\":%.2f,\"softirqPercent\":%.2f,\"stealPercent\":%.2f",
        clamp(busy * 100.0 / dtot, 0, 100),
        clamp(du * 100.0 / dtot, 0, 100),
        clamp(ds * 100.0 / dtot, 0, 100),
        clamp(dn * 100.0 / dtot, 0, 100),
        clamp(did * 100.0 / dtot, 0, 100),
        clamp(dio * 100.0 / dtot, 0, 100),
        clamp(dir * 100.0 / dtot, 0, 100),
        clamp(dsi * 100.0 / dtot, 0, 100),
        clamp(dst * 100.0 / dtot, 0, 100))
}

BEGIN {
    split_set(exclude_fstypes, excl_fs)
    split_set(exclude_ifaces, excl_if)
    dt = (uptime_curr + 0) - (uptime_prev + 0)
    if (dt <= 0) dt = 0
    sec = ""
    core_count = 0
    disk_count = 0
    iface_count = 0
    default_iface = ""
    has_load = 0
}

/^__SEC__/ {
    sec = substr($0, 8)
    next
}

sec == "PREV_STAT" {
    if ($1 == "cpu" || $1 ~ /^cpu[0-9]+$/) parse_cpu_line($1, pstat)
    next
}

sec == "CURR_STAT" {
    if ($1 == "cpu") {
        parse_cpu_line("cpu", cstat)
    } else if ($1 ~ /^cpu[0-9]+$/) {
        parse_cpu_line($1, cstat)
        core_tags[core_count] = $1
        core_count++
    }
    next
}

sec == "MEMINFO" {
    key = $1
    sub(/:$/, "", key)
    mem[key] = ($2 + 0) * 1024
    next
}

sec == "LOADAVG" {
    if (NF >= 3) {
        load1 = $1 + 0; load5 = $2 + 0; load15 = $3 + 0
        if (load1 < 0) load1 = 0; if (load5 < 0) load5 = 0; if (load15 < 0) load15 = 0
        has_load = 1
    }
    next
}

sec == "MOUNTS" {
    if (NF >= 3) {
        m_pt = $2; m_type = $3
        gsub(/\\040/, " ", m_pt)
        mount_fstype[m_pt] = m_type
    }
    next
}

sec == "PREV_DISK" {
    if (NF >= 14) {
        d = $3
        pdisk[d, "rio"]  = $4 + 0
        pdisk[d, "rsec"] = $6 + 0
        pdisk[d, "rms"]  = $7 + 0
        pdisk[d, "wio"]  = $8 + 0
        pdisk[d, "wsec"] = $10 + 0
        pdisk[d, "wms"]  = $11 + 0
        pdisk_seen[d] = 1
    }
    next
}

sec == "CURR_DISK" {
    if (NF >= 14) {
        d = $3
        cdisk[d, "rio"]  = $4 + 0
        cdisk[d, "rsec"] = $6 + 0
        cdisk[d, "rms"]  = $7 + 0
        cdisk[d, "wio"]  = $8 + 0
        cdisk[d, "wsec"] = $10 + 0
        cdisk[d, "wms"]  = $11 + 0
        cdisk_seen[d] = 1
    }
    next
}

sec == "DF" {
    if ($1 == "Filesystem" || NF < 6) next
    dev = $1
    tot_k = $2 + 0
    used_k = $3 + 0
    avail_k = $4 + 0
    mnt = $6
    for (i = 7; i <= NF; i++) mnt = mnt " " $i

    if (dev == "" || mnt == "" || tot_k <= 0) next
    if (dev in seen_disk_name) next

    fst = (mnt in mount_fstype ? mount_fstype[mnt] : "")
    if (fst != "" && (fst in excl_fs)) next
    if (dev in excl_fs) next

    seen_disk_name[dev] = 1
    if (disk_count < 256) {
        d_name[disk_count] = dev
        d_type[disk_count] = fst
        d_mnt[disk_count]  = mnt
        d_tot[disk_count]  = tot_k * 1024
        d_used[disk_count] = used_k * 1024
        d_avl[disk_count]  = avail_k * 1024
        if (d_used[disk_count] > d_tot[disk_count]) d_used[disk_count] = d_tot[disk_count]
        if (d_avl[disk_count] > d_tot[disk_count]) d_avl[disk_count] = d_tot[disk_count]
        disk_count++
    }
    next
}

sec == "PREV_NET" {
    if (index($0, ":") == 0) next
    line = $0
    sub(/^[ \t]+/, "", line)
    colon = index(line, ":")
    ifn = substr(line, 1, colon - 1)
    rest = substr(line, colon + 1)
    n = split(rest, f, /[ \t]+/)
    if (n >= 16) {
        pnet[ifn, "rxB"] = f[1] + 0
        pnet[ifn, "txB"] = f[9] + 0
        pnet_seen[ifn] = 1
    }
    next
}

sec == "CURR_NET" {
    if (index($0, ":") == 0) next
    line = $0
    sub(/^[ \t]+/, "", line)
    colon = index(line, ":")
    ifn = substr(line, 1, colon - 1)
    if (ifn == "" || (ifn in excl_if) || (ifn in seen_iface)) next
    rest = substr(line, colon + 1)
    n = split(rest, f, /[ \t]+/)
    if (n >= 16 && iface_count < 256) {
        seen_iface[ifn] = 1
        if_name[iface_count] = ifn
        if_rxB[iface_count] = f[1] + 0
        if_rxP[iface_count] = f[2] + 0
        if_rxE[iface_count] = f[3] + 0
        if_rxD[iface_count] = f[4] + 0
        if_rxF[iface_count] = f[5] + 0
        if_rxFr[iface_count] = f[6] + 0
        if_rxC[iface_count] = f[7] + 0
        if_rxM[iface_count] = f[8] + 0
        if_txB[iface_count] = f[9] + 0
        if_txP[iface_count] = f[10] + 0
        if_txE[iface_count] = f[11] + 0
        if_txD[iface_count] = f[12] + 0
        if_txF[iface_count] = f[13] + 0
        if_txCo[iface_count] = f[14] + 0
        if_txCa[iface_count] = f[15] + 0
        if_txC[iface_count] = f[16] + 0
        iface_count++
    }
    next
}

sec == "ROUTE" {
    if ($2 == "00000000" && default_iface == "" && ($1 in seen_iface)) {
        default_iface = $1
    }
    next
}

sec == "SNMP" {
    if (include_protocols != 1) next
    proto = $1
    sub(/:$/, "", proto)
    if (proto == "Ip" || proto == "Icmp" || proto == "Tcp" || proto == "Udp") {
        if (!(proto in snmp_hdr_seen)) {
            snmp_hdr_seen[proto] = 1
            snmp_n[proto] = NF - 1
            for (i = 2; i <= NF; i++) snmp_k[proto, i - 1] = $i
        } else {
            for (i = 2; i <= NF && (i - 1) <= snmp_n[proto]; i++) {
                k = snmp_k[proto, i - 1]
                snmp_v[proto, k] = $i + 0
            }
            snmp_val_seen[proto] = 1
        }
    }
    next
}

END {
    if (core_count < 1) core_count = 1
    up_sec = floor_int(uptime_curr + 0)
    if (up_sec > 1000000000000) up_sec = 1000000000000

    # Memory calculations obeying NeoServer strict invariants:
    # usedBytes + bufferBytes + cacheBytes <= totalBytes AND availableBytes <= totalBytes
    m_tot = ("MemTotal" in mem ? mem["MemTotal"] : 0)
    m_free = ("MemFree" in mem ? mem["MemFree"] : 0)
    m_buf = ("Buffers" in mem ? mem["Buffers"] : 0)
    m_cache = ("Cached" in mem ? mem["Cached"] : 0) + ("SReclaimable" in mem ? mem["SReclaimable"] : 0)
    m_used = m_tot - m_free - m_buf - m_cache
    if (m_used < 0) {
        m_used = m_tot - m_free
        if (m_used < 0) m_used = 0
        m_buf = 0
        m_cache = 0
    }
    if (m_used + m_buf + m_cache > m_tot) {
        rem = m_tot - m_used
        if (rem < 0) rem = 0
        if (m_buf > rem) {
            m_buf = rem
            m_cache = 0
        } else {
            m_cache = rem - m_buf
        }
    }
    if ("MemAvailable" in mem) {
        m_avail = mem["MemAvailable"]
    } else {
        m_avail = m_tot - m_used
    }
    if (m_avail < 0) m_avail = 0
    if (m_avail > m_tot) m_avail = m_tot

    # Swap
    s_tot = ("SwapTotal" in mem ? mem["SwapTotal"] : 0)
    s_free = ("SwapFree" in mem ? mem["SwapFree"] : 0)
    s_used = s_tot - s_free
    if (s_used < 0) s_used = 0
    if (s_used > s_tot) s_used = s_tot

    printf "{\"version\":1,\"timestamp\":%s,\"hostname\":\"%s\",\"os\":\"%s\",\"uptimeSeconds\":%.0f",
        sample_ts, jesc(host_val), jesc(os_val), up_sec

    # CPU
    printf ",\"cpu\":{"
    if (cpu_model != "") {
        printf "\"model\":\"%s\",", jesc(cpu_model)
    }
    printf "\"coreCount\":%d,%s", core_count, emit_cpu_metrics("cpu")
    if (cpu_temp != "") {
        printf ",\"temperatureCelsius\":%s", cpu_temp
    }
    if (core_count > 0 && core_count <= 256 && (core_tags[0] != "")) {
        printf ",\"cores\":["
        for (i = 0; i < core_count; i++) {
            if (i > 0) printf ","
            printf "{%s}", emit_cpu_metrics(core_tags[i])
        }
        printf "]"
    }
    printf "}"

    # Load
    if (has_load) {
        printf ",\"load\":{\"one\":%.2f,\"five\":%.2f,\"fifteen\":%.2f}", load1, load5, load15
    }

    # Memory
    printf ",\"memory\":{\"totalBytes\":%.0f,\"usedBytes\":%.0f,\"availableBytes\":%.0f,\"bufferBytes\":%.0f,\"cacheBytes\":%.0f}",
        m_tot, m_used, m_avail, m_buf, m_cache

    # Swap (emit when swap exists)
    if (s_tot > 0) {
        printf ",\"swap\":{\"totalBytes\":%.0f,\"usedBytes\":%.0f}", s_tot, s_used
    }

    # Disks
    printf ",\"disks\":["
    for (i = 0; i < disk_count; i++) {
        if (i > 0) printf ","
        upct = (d_tot[i] > 0 ? clamp(d_used[i] * 100.0 / d_tot[i], 0, 100) : 0)
        printf "{\"name\":\"%s\"", jesc(d_name[i])
        if (d_type[i] != "") printf ",\"type\":\"%s\"", jesc(d_type[i])
        printf ",\"mount\":\"%s\",\"totalBytes\":%.0f,\"usedBytes\":%.0f,\"availableBytes\":%.0f,\"usedPercent\":%.1f",
            jesc(d_mnt[i]), d_tot[i], d_used[i], d_avl[i], upct

        if (include_disk_io == 1) {
            bdev = d_name[i]
            sub(/^\/dev\//, "", bdev)
            if (bdev in cdisk_seen) {
                rbytes = cdisk[bdev, "rsec"] * 512
                wbytes = cdisk[bdev, "wsec"] * 512
                rbps = 0; wbps = 0; riops = 0; wiops = 0; rwait = 0; wwait = 0
                if (dt > 0 && (bdev in pdisk_seen)) {
                    drsec = cdisk[bdev, "rsec"] - pdisk[bdev, "rsec"]
                    dwsec = cdisk[bdev, "wsec"] - pdisk[bdev, "wsec"]
                    drio  = cdisk[bdev, "rio"]  - pdisk[bdev, "rio"]
                    dwio  = cdisk[bdev, "wio"]  - pdisk[bdev, "wio"]
                    drms  = cdisk[bdev, "rms"]  - pdisk[bdev, "rms"]
                    dwms  = cdisk[bdev, "wms"]  - pdisk[bdev, "wms"]
                    if (drsec > 0) rbps = (drsec * 512.0) / dt
                    if (dwsec > 0) wbps = (dwsec * 512.0) / dt
                    if (drio > 0)  riops = floor_int(drio / dt)
                    if (dwio > 0)  wiops = floor_int(dwio / dt)
                    if (drio > 0 && drms > 0) rwait = drms / drio
                    if (dwio > 0 && dwms > 0) wwait = dwms / dwio
                }
                printf ",\"io\":{\"readBytesPerSecond\":%.2f,\"writeBytesPerSecond\":%.2f,\"readBytes\":%.0f,\"writeBytes\":%.0f,\"readIOPS\":%.0f,\"writeIOPS\":%.0f,\"readWaitMilliseconds\":%.2f,\"writeWaitMilliseconds\":%.2f}",
                    rbps, wbps, rbytes, wbytes, riops, wiops, rwait, wwait
            }
        }
        printf "}"
    }
    printf "]"

    # Network
    if (iface_count > 0 && default_iface == "") {
        default_iface = if_name[0]
    }
    printf ",\"network\":{"
    if (iface_count > 0) {
        printf "\"defaultInterface\":\"%s\",", jesc(default_iface)
    }
    printf "\"interfaces\":["
    for (i = 0; i < iface_count; i++) {
        if (i > 0) printf ","
        ifn = if_name[i]
        rx_rate = 0; tx_rate = 0
        if (dt > 0 && (ifn in pnet_seen)) {
            drx = if_rxB[i] - pnet[ifn, "rxB"]
            dtx = if_txB[i] - pnet[ifn, "txB"]
            if (drx > 0) rx_rate = floor_int(drx / dt)
            if (dtx > 0) tx_rate = floor_int(dtx / dt)
        }
        printf "{\"name\":\"%s\",\"receivedBytes\":%.0f,\"sentBytes\":%.0f,\"receiveBytesPerSecond\":%.0f,\"sendBytesPerSecond\":%.0f,\"rxPackets\":%.0f,\"rxErrors\":%.0f,\"rxDrops\":%.0f,\"rxFifo\":%.0f,\"rxFrame\":%.0f,\"rxCompressed\":%.0f,\"rxMulticast\":%.0f,\"txPackets\":%.0f,\"txErrors\":%.0f,\"txDrops\":%.0f,\"txFifo\":%.0f,\"txColls\":%.0f,\"txCarrier\":%.0f,\"txCompressed\":%.0f}",
            jesc(ifn), if_rxB[i], if_txB[i], rx_rate, tx_rate,
            if_rxP[i], if_rxE[i], if_rxD[i], if_rxF[i], if_rxFr[i], if_rxC[i], if_rxM[i],
            if_txP[i], if_txE[i], if_txD[i], if_txF[i], if_txCo[i], if_txCa[i], if_txC[i]
    }
    printf "]}"

    # Protocols (optional)
    if (include_protocols == 1 && (("Tcp" in snmp_val_seen) || ("Udp" in snmp_val_seen) || ("Ip" in snmp_val_seen) || ("Icmp" in snmp_val_seen))) {
        printf ",\"protocols\":{"
        pfirst = 1
        if ("Ip" in snmp_val_seen) {
            if (!pfirst) printf ","; pfirst = 0
            printf "\"ip\":{\"forwarding\":%.0f,\"defaultTTL\":%.0f,\"inReceives\":%.0f,\"inHdrErrors\":%.0f,\"inAddrErrors\":%.0f,\"forwDatagrams\":%.0f,\"inUnknownProtos\":%.0f,\"inDiscards\":%.0f,\"inDelivers\":%.0f,\"outRequests\":%.0f,\"outDiscards\":%.0f,\"outNoRoutes\":%.0f,\"reasmTimeout\":%.0f,\"reasmReqds\":%.0f,\"reasmOKs\":%.0f,\"reasmFails\":%.0f,\"fragOKs\":%.0f,\"fragFails\":%.0f,\"fragCreates\":%.0f}",
                clamp(snmp_v["Ip","Forwarding"],0,9e15), clamp(snmp_v["Ip","DefaultTTL"],0,9e15),
                clamp(snmp_v["Ip","InReceives"],0,9e15), clamp(snmp_v["Ip","InHdrErrors"],0,9e15),
                clamp(snmp_v["Ip","InAddrErrors"],0,9e15), clamp(snmp_v["Ip","ForwDatagrams"],0,9e15),
                clamp(snmp_v["Ip","InUnknownProtos"],0,9e15), clamp(snmp_v["Ip","InDiscards"],0,9e15),
                clamp(snmp_v["Ip","InDelivers"],0,9e15), clamp(snmp_v["Ip","OutRequests"],0,9e15),
                clamp(snmp_v["Ip","OutDiscards"],0,9e15), clamp(snmp_v["Ip","OutNoRoutes"],0,9e15),
                clamp(snmp_v["Ip","ReasmTimeout"],0,9e15), clamp(snmp_v["Ip","ReasmReqds"],0,9e15),
                clamp(snmp_v["Ip","ReasmOKs"],0,9e15), clamp(snmp_v["Ip","ReasmFails"],0,9e15),
                clamp(snmp_v["Ip","FragOKs"],0,9e15), clamp(snmp_v["Ip","FragFails"],0,9e15),
                clamp(snmp_v["Ip","FragCreates"],0,9e15)
        }
        if ("Icmp" in snmp_val_seen) {
            if (!pfirst) printf ","; pfirst = 0
            printf "\"icmp\":{\"inMsgs\":%.0f,\"inErrors\":%.0f,\"inCsumErrors\":%.0f,\"inDestUnreachs\":%.0f,\"inTimeExcds\":%.0f,\"inParmProbs\":%.0f,\"inSrcQuenchs\":%.0f,\"inRedirects\":%.0f,\"inEchos\":%.0f,\"inEchoReps\":%.0f,\"inTimestamps\":%.0f,\"inTimestampReps\":%.0f,\"inAddrMasks\":%.0f,\"inAddrMaskReps\":%.0f,\"outMsgs\":%.0f,\"outErrors\":%.0f,\"outCsumErrors\":%.0f,\"outDestUnreachs\":%.0f,\"outTimeExcds\":%.0f,\"outParmProbs\":%.0f,\"outSrcQuenchs\":%.0f,\"outRedirects\":%.0f,\"outEchos\":%.0f,\"outEchoReps\":%.0f,\"outTimestamps\":%.0f,\"outTimestampReps\":%.0f,\"outAddrMasks\":%.0f,\"outAddrMaskReps\":%.0f}",
                clamp(snmp_v["Icmp","InMsgs"],0,9e15), clamp(snmp_v["Icmp","InErrors"],0,9e15),
                clamp(snmp_v["Icmp","InCsumErrors"],0,9e15), clamp(snmp_v["Icmp","InDestUnreachs"],0,9e15),
                clamp(snmp_v["Icmp","InTimeExcds"],0,9e15), clamp(snmp_v["Icmp","InParmProbs"],0,9e15),
                clamp(snmp_v["Icmp","InSrcQuenchs"],0,9e15), clamp(snmp_v["Icmp","InRedirects"],0,9e15),
                clamp(snmp_v["Icmp","InEchos"],0,9e15), clamp(snmp_v["Icmp","InEchoReps"],0,9e15),
                clamp(snmp_v["Icmp","InTimestamps"],0,9e15), clamp(snmp_v["Icmp","InTimestampReps"],0,9e15),
                clamp(snmp_v["Icmp","InAddrMasks"],0,9e15), clamp(snmp_v["Icmp","InAddrMaskReps"],0,9e15),
                clamp(snmp_v["Icmp","OutMsgs"],0,9e15), clamp(snmp_v["Icmp","OutErrors"],0,9e15),
                clamp(snmp_v["Icmp","OutCsumErrors"],0,9e15), clamp(snmp_v["Icmp","OutDestUnreachs"],0,9e15),
                clamp(snmp_v["Icmp","OutTimeExcds"],0,9e15), clamp(snmp_v["Icmp","OutParmProbs"],0,9e15),
                clamp(snmp_v["Icmp","OutSrcQuenchs"],0,9e15), clamp(snmp_v["Icmp","OutRedirects"],0,9e15),
                clamp(snmp_v["Icmp","OutEchos"],0,9e15), clamp(snmp_v["Icmp","OutEchoReps"],0,9e15),
                clamp(snmp_v["Icmp","OutTimestamps"],0,9e15), clamp(snmp_v["Icmp","OutTimestampReps"],0,9e15),
                clamp(snmp_v["Icmp","OutAddrMasks"],0,9e15), clamp(snmp_v["Icmp","OutAddrMaskReps"],0,9e15)
        }
        if ("Tcp" in snmp_val_seen) {
            if (!pfirst) printf ","; pfirst = 0
            mc = snmp_v["Tcp","MaxConn"]
            if (mc < -1) mc = -1
            printf "\"tcp\":{\"rtoAlgorithm\":%.0f,\"rtoMin\":%.0f,\"rtoMax\":%.0f,\"maxConn\":%.0f,\"activeOpens\":%.0f,\"passiveOpens\":%.0f,\"attemptFails\":%.0f,\"estabResets\":%.0f,\"currEstab\":%.0f,\"inSegs\":%.0f,\"outSegs\":%.0f,\"retransSegs\":%.0f,\"inErrs\":%.0f,\"outRsts\":%.0f}",
                clamp(snmp_v["Tcp","RtoAlgorithm"],0,9e15), clamp(snmp_v["Tcp","RtoMin"],0,9e15),
                clamp(snmp_v["Tcp","RtoMax"],0,9e15), mc,
                clamp(snmp_v["Tcp","ActiveOpens"],0,9e15), clamp(snmp_v["Tcp","PassiveOpens"],0,9e15),
                clamp(snmp_v["Tcp","AttemptFails"],0,9e15), clamp(snmp_v["Tcp","EstabResets"],0,9e15),
                clamp(snmp_v["Tcp","CurrEstab"],0,9e15), clamp(snmp_v["Tcp","InSegs"],0,9e15),
                clamp(snmp_v["Tcp","OutSegs"],0,9e15), clamp(snmp_v["Tcp","RetransSegs"],0,9e15),
                clamp(snmp_v["Tcp","InErrs"],0,9e15), clamp(snmp_v["Tcp","OutRsts"],0,9e15)
        }
        if ("Udp" in snmp_val_seen) {
            if (!pfirst) printf ","; pfirst = 0
            printf "\"udp\":{\"inDatagrams\":%.0f,\"noPorts\":%.0f,\"inErrors\":%.0f,\"outDatagrams\":%.0f,\"rcvbufErrors\":%.0f,\"sndbufErrors\":%.0f,\"inCsumErrors\":%.0f,\"ignoredMulti\":%.0f}",
                clamp(snmp_v["Udp","InDatagrams"],0,9e15), clamp(snmp_v["Udp","NoPorts"],0,9e15),
                clamp(snmp_v["Udp","InErrors"],0,9e15), clamp(snmp_v["Udp","OutDatagrams"],0,9e15),
                clamp(snmp_v["Udp","RcvbufErrors"],0,9e15), clamp(snmp_v["Udp","SndbufErrors"],0,9e15),
                clamp(snmp_v["Udp","InCsumErrors"],0,9e15), clamp(snmp_v["Udp","IgnoredMulti"],0,9e15)
        }
        printf "}"
    }

    printf "}\n"
}' "$BUNDLE_FILE" > "$JSON_TMP"

# Update saved snapshots for next delta run
save_snapshot "$CURR_UPTIME"
printf '%s\n' "$SAMPLE_TS" > "$LAST_TS_FILE.tmp.$$" && mv -f "$LAST_TS_FILE.tmp.$$" "$LAST_TS_FILE"

# Enforce NeoServer 2 MiB hard ceiling before publish
PAYLOAD_BYTES=$(wc -c < "$JSON_TMP" | awk '{print $1}')
if [ "$PAYLOAD_BYTES" -le 2 ] || [ "$PAYLOAD_BYTES" -gt 2097152 ]; then
    printf 'Generated JSON size %s bytes violates NeoServer (0, 2097152] limit.\n' "$PAYLOAD_BYTES" >&2
    exit 1
fi

# Optional external schema validator gate
if [ -n "$VALIDATOR_CMD" ]; then
    if ! $VALIDATOR_CMD "$JSON_TMP" >/dev/null 2>&1; then
        printf 'Generated JSON failed external validator: %s\n' "$VALIDATOR_CMD" >&2
        exit 1
    fi
fi

# Publish atomically (or print to stdout)
if [ -z "$OUTPUT_FILE" ] || [ "$OUTPUT_FILE" = "-" ]; then
    cat "$JSON_TMP"
else
    OUT_DIR=$(dirname "$OUTPUT_FILE")
    OUT_BASE=$(basename "$OUTPUT_FILE")
    mkdir -p "$OUT_DIR"
    STAGE_FILE="$OUT_DIR/.${OUT_BASE}.tmp.$$"
    cp "$JSON_TMP" "$STAGE_FILE"
    chmod 0644 "$STAGE_FILE" 2>/dev/null || true
    mv -f "$STAGE_FILE" "$OUTPUT_FILE"
fi
