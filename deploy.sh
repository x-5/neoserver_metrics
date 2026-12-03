#!/bin/sh
# ==============================================================================
# NeoServer Custom Metrics - Interactive Deployment & Operations Wizard
# Supports:
#   1. Single-Server Mode (Linux, macOS, BusyBox / OpenWrt / ASUSWRT-Merlin / NAS)
#   2. Multi-Target SSH Gateway Mode (SSH Pull, HTTP Push, Windows/SNMP/External)
#   3. End-to-End Protocol v1 Verification & Diagnostics
#   4. NeoServer App Configuration Export (Server Name & Startup Script)
#   5. Clean Uninstall & Rollback to NeoServer Built-in Collection
#
# POSIX sh compatible (no bash/dialog/python required to run wizard).
# ==============================================================================

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ASSETS_DIR="${NEOSERVER_ASSETS_DIR:-$SCRIPT_DIR}"

# ANSI colors (auto-disabled if not a tty or NO_COLOR set)
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$(printf '\033[0m')
    C_BOLD=$(printf '\033[1m')
    C_DIM=$(printf '\033[2m')
    C_CYAN=$(printf '\033[36m')
    C_GREEN=$(printf '\033[32m')
    C_YELLOW=$(printf '\033[33m')
    C_RED=$(printf '\033[31m')
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

info()  { printf '%s[INFO]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
hr()    { printf '%s----------------------------------------------------------------------%s\n' "$C_DIM" "$C_RESET"; }

# Defaults / CLI parameters
NON_INTERACTIVE=0
ACTION_MODE=""
INSTALL_STRATEGY=""
ENGINE="auto"
BIN_DIR=""
LIB_DIR=""
CACHE_DIR=""
CONFIG_DIR=""
INTERVAL=10
MAX_AGE=300
STRICT_MAX_AGE=0
SCHEDULER="auto"
SERVER_NAME=""
PUSH_BIND="127.0.0.1"
PUSH_PORT=9108
ENABLE_PUSH_SERVER=0
PURGE_DATA=0
CLI_TARGETS=""

usage() {
    cat <<'EOF'
NeoServer Custom Metrics Interactive Deployment Script

Usage:
  sh deploy.sh                           Launch interactive deployment menu
  sh deploy.sh [options]                 Run with presets or --non-interactive

Options:
  --non-interactive                      Skip prompts and execute --mode
  --mode single|gateway|verify|uninstall Operation mode
  --install-strategy system|user|function Single-server install placement
  --engine auto|posix|python             Collector engine selection
  --bin-dir DIR                          Directory for neoserver_metrics binary
  --lib-dir DIR                          Directory for collectors/scripts
  --cache-dir DIR                        Directory for cached JSON samples
  --config-dir DIR                       Directory for gateway config/registries
  --interval SECONDS                     Background collection interval (default: 10)
  --max-age SECONDS                      Stale sample threshold (default: 300; 0=off)
  --strict-max-age 0|1                   Exit non-zero when stale (default: 0)
  --scheduler auto|systemd|cron|daemon|none Scheduler backend
  --server-name NAME                     NeoServer Server Name (for verification)
  --add-target "NAME|SLUG|MODE|ENDPOINT" Add gateway target (repeatable)
  --enable-push-server                   Generate HTTP Push config/service in gateway mode
  --push-bind HOST                       HTTP Push bind address (default: 127.0.0.1)
  --push-port PORT                       HTTP Push listen port (default: 9108)
  --purge-data                           Also delete cache/config on uninstall
  -h, --help                             Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --non-interactive) NON_INTERACTIVE=1; shift ;;
        --mode) ACTION_MODE="$2"; shift 2 ;;
        --install-strategy) INSTALL_STRATEGY="$2"; shift 2 ;;
        --engine) ENGINE="$2"; shift 2 ;;
        --bin-dir) BIN_DIR="$2"; shift 2 ;;
        --lib-dir) LIB_DIR="$2"; shift 2 ;;
        --cache-dir) CACHE_DIR="$2"; shift 2 ;;
        --config-dir) CONFIG_DIR="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --max-age) MAX_AGE="$2"; shift 2 ;;
        --strict-max-age) STRICT_MAX_AGE="$2"; shift 2 ;;
        --scheduler) SCHEDULER="$2"; shift 2 ;;
        --server-name) SERVER_NAME="$2"; shift 2 ;;
        --add-target)
            if [ -z "$CLI_TARGETS" ]; then
                CLI_TARGETS="$2"
            else
                CLI_TARGETS=$(printf '%s\n%s' "$CLI_TARGETS" "$2")
            fi
            shift 2 ;;
        --enable-push-server) ENABLE_PUSH_SERVER=1; shift ;;
        --push-bind) PUSH_BIND="$2"; shift 2 ;;
        --push-port) PUSH_PORT="$2"; shift 2 ;;
        --purge-data) PURGE_DATA=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) err "Unknown option: $1"; usage; exit 2 ;;
    esac
done

# ==============================================================================
# Environment Detection
# ==============================================================================
IS_ROOT=0
if [ "$(id -u)" = "0" ]; then
    IS_ROOT=1
fi
CUR_USER=$(id -un 2>/dev/null || echo "${USER:-root}")
OS_KERNEL=$(uname -s 2>/dev/null || echo "Unknown")
ARCH=$(uname -m 2>/dev/null || echo "Unknown")

IS_BUSYBOX=0
if command -v busybox >/dev/null 2>&1 || [ -r /etc/openwrt_release ] || [ -d /jffs/scripts ]; then
    IS_BUSYBOX=1
fi

HAS_PYTHON3=0
PYTHON3_VER="none"
if command -v python3 >/dev/null 2>&1; then
    _pver=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo "")
    if [ -n "$_pver" ]; then
        _maj=$(printf '%s' "$_pver" | cut -d. -f1)
        _min=$(printf '%s' "$_pver" | cut -d. -f2)
        if [ "$_maj" -gt 3 ] || { [ "$_maj" -eq 3 ] && [ "$_min" -ge 8 ]; }; then
            HAS_PYTHON3=1
            PYTHON3_VER="$_pver"
        fi
    fi
fi

HAS_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    HAS_SYSTEMD=1
fi

HAS_CRON=0
if command -v crontab >/dev/null 2>&1; then
    HAS_CRON=1
fi

EXISTING_CMD=$(command -v neoserver_metrics 2>/dev/null || true)

detect_default_paths() {
    _strat="${1:-}"
    if [ -z "$_strat" ]; then
        if [ "$IS_ROOT" = "1" ]; then
            _strat="system"
        else
            _strat="user"
        fi
    fi
    if [ "$_strat" = "system" ]; then
        if [ -z "$BIN_DIR" ]; then
            if [ -d /opt/bin ] && [ ! -w /usr/local/bin ] 2>/dev/null; then
                BIN_DIR="/opt/bin"
            else
                BIN_DIR="/usr/local/bin"
            fi
        fi
        if [ -z "$LIB_DIR" ]; then LIB_DIR="/usr/local/lib/neoserver-metrics"; fi
        if [ -z "$CACHE_DIR" ]; then CACHE_DIR="/var/lib/neoserver-metrics"; fi
        if [ -z "$CONFIG_DIR" ]; then CONFIG_DIR="/etc/neoserver-metrics"; fi
    else
        if [ -z "$BIN_DIR" ]; then BIN_DIR="$HOME/.local/bin"; fi
        if [ -z "$LIB_DIR" ]; then LIB_DIR="$HOME/.local/lib/neoserver-metrics"; fi
        if [ -z "$CACHE_DIR" ]; then CACHE_DIR="$HOME/.local/share/neoserver-metrics"; fi
        if [ -z "$CONFIG_DIR" ]; then CONFIG_DIR="$HOME/.config/neoserver-metrics"; fi
    fi
}

prompt_val() {
    _label="$1"
    _default="$2"
    if [ "$NON_INTERACTIVE" = "1" ]; then
        printf '%s' "$_default"
        return 0
    fi
    printf '%s [%s]: ' "$_label" "$_default" >&2
    IFS= read -r _ans || _ans=""
    if [ -z "$_ans" ]; then
        printf '%s' "$_default"
    else
        printf '%s' "$_ans"
    fi
}

prompt_yesno() {
    _label="$1"
    _default="$2" # y or n
    if [ "$NON_INTERACTIVE" = "1" ]; then
        [ "$_default" = "y" ] && return 0 || return 1
    fi
    if [ "$_default" = "y" ]; then
        _hint="Y/n"
    else
        _hint="y/N"
    fi
    printf '%s (%s): ' "$_label" "$_hint" >&2
    IFS= read -r _ans || _ans=""
    case "$_ans" in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
        [Nn]|[Nn][Oo]) return 1 ;;
        '') [ "$_default" = "y" ] && return 0 || return 1 ;;
        *) [ "$_default" = "y" ] && return 0 || return 1 ;;
    esac
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

slugify() {
    printf '%s' "$1" \
        | tr '[:upper:]' '[:lower:]' \
        | sed 's/[^a-z0-9._-]/-/g; s/-\{2,\}/-/g; s/^[.-]*//; s/[.-]*$//'
}

gen_token() {
    if [ "$HAS_PYTHON3" = "1" ]; then
        python3 -c 'import secrets; print(secrets.token_urlsafe(24))'
    elif [ -r /dev/urandom ]; then
        tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 32 || printf 'nsm_%s_%s' "$(date +%s)" "$$"
    else
        printf 'nsm_%s_%s' "$(date +%s)" "$$"
    fi
}

show_env_banner() {
    printf '\n%s%s======================================================================%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET"
    printf '%s%s  NeoServer Custom Metrics (JSON v1) 交互式部署与运维向导%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET"
    printf '%s%s======================================================================%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET"
    printf '  宿主系统   : %s (%s)  |  当前用户: %s (root=%s)\n' "$OS_KERNEL" "$ARCH" "$CUR_USER" "$IS_ROOT"
    printf '  Python 3   : %s  |  BusyBox/路由器特征: %s\n' "$PYTHON3_VER" "$IS_BUSYBOX"
    printf '  可用调度器 : systemd=%s  cron=%s  daemon=1\n' "$HAS_SYSTEMD" "$HAS_CRON"
    printf '  现有命令   : %s\n' "${EXISTING_CMD:-未安装 (当前走 NeoServer 内置采集)}"
    hr
}

install_core_assets() {
    mkdir -p "$LIB_DIR/collectors" "$LIB_DIR/validator" "$LIB_DIR/gateway" "$LIB_DIR/cron" "$CACHE_DIR" "$CONFIG_DIR"

    cp "$ASSETS_DIR/collectors/collect_posix.sh" "$LIB_DIR/collectors/collect_posix.sh"
    chmod 0755 "$LIB_DIR/collectors/collect_posix.sh"

    if [ -f "$ASSETS_DIR/collectors/collect_python.py" ]; then
        cp "$ASSETS_DIR/collectors/collect_python.py" "$LIB_DIR/collectors/collect_python.py"
        chmod 0755 "$LIB_DIR/collectors/collect_python.py"
    fi
    if [ -f "$ASSETS_DIR/validator/validate_metrics.py" ]; then
        cp "$ASSETS_DIR/validator/validate_metrics.py" "$LIB_DIR/validator/validate_metrics.py"
        chmod 0755 "$LIB_DIR/validator/validate_metrics.py"
    fi
    if [ -f "$ASSETS_DIR/gateway/render_router.sh" ]; then
        cp "$ASSETS_DIR/gateway/render_router.sh" "$LIB_DIR/gateway/render_router.sh"
        chmod 0755 "$LIB_DIR/gateway/render_router.sh"
    fi
    if [ -f "$ASSETS_DIR/gateway/gateway_push_server.py" ]; then
        cp "$ASSETS_DIR/gateway/gateway_push_server.py" "$LIB_DIR/gateway/gateway_push_server.py"
        chmod 0755 "$LIB_DIR/gateway/gateway_push_server.py"
    fi
    if [ -f "$ASSETS_DIR/gateway/gateway_ssh_pull.sh" ]; then
        cp "$ASSETS_DIR/gateway/gateway_ssh_pull.sh" "$LIB_DIR/gateway/gateway_ssh_pull.sh"
        chmod 0755 "$LIB_DIR/gateway/gateway_ssh_pull.sh"
    fi
    if [ -f "$ASSETS_DIR/templates/cron/collect-loop.sh" ]; then
        cp "$ASSETS_DIR/templates/cron/collect-loop.sh" "$LIB_DIR/cron/collect-loop.sh"
        chmod 0755 "$LIB_DIR/cron/collect-loop.sh"
    fi
}

write_single_reader() {
    _out_bin="$1"
    _cache_file="$2"
    _log_file="$3"
    mkdir -p "$(dirname "$_out_bin")"

    _q_cache=$(sh_quote "$_cache_file")
    _q_log=$(sh_quote "$_log_file")
    _tmp="${_out_bin}.tmp.$$"

    cat > "$_tmp" <<EOF
#!/bin/sh
# NeoServer Custom Metrics - Single-Server Reader
# Generated by neoserver_metrics deploy wizard.
# Argument \$1 is the NeoServer Server Name (ignored in single-server mode).

set -eu

CACHE_FILE=$_q_cache
MAX_AGE_SECONDS=$MAX_AGE
STRICT_MAX_AGE=$STRICT_MAX_AGE
LOG_FILE=$_q_log

if [ ! -r "\$CACHE_FILE" ]; then
    printf '%s\n' "NeoServer metrics cache missing: \$CACHE_FILE" >&2
    exit 3
fi

if [ "\$MAX_AGE_SECONDS" -gt 0 ] 2>/dev/null; then
    NOW_EPOCH=\$(date +%s 2>/dev/null || echo 0)
    FILE_MTIME=\$(stat -c %Y "\$CACHE_FILE" 2>/dev/null || stat -f %m "\$CACHE_FILE" 2>/dev/null || echo 0)
    if [ "\$NOW_EPOCH" -gt 0 ] && [ "\$FILE_MTIME" -gt 0 ]; then
        AGE=\$((NOW_EPOCH - FILE_MTIME))
        if [ "\$AGE" -gt "\$MAX_AGE_SECONDS" ]; then
            if [ -n "\$LOG_FILE" ]; then
                printf '%s WARN stale single-server sample age=%ss limit=%ss\n' "\$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo now)" "\$AGE" "\$MAX_AGE_SECONDS" >> "\$LOG_FILE" 2>/dev/null || true
            fi
            if [ "\$STRICT_MAX_AGE" = "1" ]; then
                printf '%s\n' "Stale metrics sample (age=\${AGE}s > \${MAX_AGE_SECONDS}s)" >&2
                exit 4
            fi
        fi
    fi
fi

exec cat "\$CACHE_FILE"
EOF
    chmod 0755 "$_tmp"
    mv -f "$_tmp" "$_out_bin"
}

install_scheduler_single() {
    _sched="$1"
    _collector_runner="$2"
    _state_dir="$3"
    _log_file="$4"

    if [ "$_sched" = "auto" ]; then
        if [ "$HAS_SYSTEMD" = "1" ] && [ "$IS_ROOT" = "1" ]; then
            _sched="systemd"
        elif [ "$HAS_CRON" = "1" ]; then
            _sched="cron"
        else
            _sched="daemon"
        fi
    fi

    case "$_sched" in
        systemd)
            if [ "$IS_ROOT" = "1" ] && [ -d /etc/systemd/system ]; then
                _unit_dir="/etc/systemd/system"
                _sctl="systemctl"
            else
                _unit_dir="$HOME/.config/systemd/user"
                mkdir -p "$_unit_dir"
                _sctl="systemctl --user"
            fi
            cat > "$_unit_dir/neoserver-metrics-collector.service" <<EOF
[Unit]
Description=NeoServer Custom Metrics Background Collector
After=network-online.target

[Service]
Type=oneshot
ExecStart=$_collector_runner
Nice=10
StandardOutput=null
StandardError=journal
TimeoutStartSec=25s
EOF
            cat > "$_unit_dir/neoserver-metrics-collector.timer" <<EOF
[Unit]
Description=Periodic NeoServer Custom Metrics Collection Timer

[Timer]
OnBootSec=5s
OnUnitActiveSec=${INTERVAL}s
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
            $_sctl daemon-reload >/dev/null 2>&1 || true
            $_sctl enable --now neoserver-metrics-collector.timer >/dev/null 2>&1 || warn "systemctl 启用失败，请手动执行: $_sctl enable --now neoserver-metrics-collector.timer"
            ok "已配置 systemd timer (间隔 ${INTERVAL}s): $_unit_dir/neoserver-metrics-collector.timer"
            ;;
        cron)
            _cron_line="* * * * * $LIB_DIR/cron/collect-loop.sh --mode cron --interval $INTERVAL --lock-dir '$_state_dir/cron.lock' --log-file '$_log_file' -- '$_collector_runner' # neoserver-metrics"
            _cur_cron=$(crontab -l 2>/dev/null | grep -v '# neoserver-metrics$' || true)
            {
                if [ -n "$_cur_cron" ]; then printf '%s\n' "$_cur_cron"; fi
                printf '%s\n' "$_cron_line"
            } | crontab -
            ok "已写入 crontab 亚分钟采集任务 (间隔 ${INTERVAL}s)"
            ;;
        daemon)
            _pid_file="$_state_dir/collector.pid"
            if [ -r "$_pid_file" ]; then
                _old_pid=$(cat "$_pid_file" 2>/dev/null || true)
                [ -n "$_old_pid" ] && kill "$_old_pid" 2>/dev/null || true
            fi
            nohup "$LIB_DIR/cron/collect-loop.sh" \
                --mode daemon \
                --interval "$INTERVAL" \
                --pid-file "$_pid_file" \
                --log-file "$_log_file" \
                -- "$_collector_runner" >/dev/null 2>&1 &
            ok "已启动后台 POSIX 采集守护进程 (间隔 ${INTERVAL}s, PID文件: $_pid_file)"
            ;;
        none)
            info "已跳过后台调度器安装（可随时手动运行 $_collector_runner）"
            ;;
        *)
            warn "未知调度器选项: $_sched，已跳过调度器安装。"
            ;;
    esac
}

# ==============================================================================
# Verification & Diagnostics Engine
# ==============================================================================
run_verification() {
    _cmd_path="$1"
    _sname="$2"
    _is_gateway="${3:-0}"

    hr
    info "执行端到端协议合规验收: $_cmd_path '$_sname'"
    if [ ! -x "$_cmd_path" ]; then
        err "可执行文件不存在或无执行权限: $_cmd_path"
        return 1
    fi

    _vtmp_dir="${TMPDIR:-/tmp}/neoserver-verify.$$"
    mkdir -p "$_vtmp_dir"
    _out_f="$_vtmp_dir/stdout.json"
    _err_f="$_vtmp_dir/stderr.txt"

    _t0=$(date +%s 2>/dev/null || echo 0)
    set +e
    "$_cmd_path" "$_sname" > "$_out_f" 2> "$_err_f"
    _rc=$?
    set -e
    _t1=$(date +%s 2>/dev/null || echo 0)

    _elapsed=$((_t1 - _t0))
    _bytes=$(wc -c < "$_out_f" | awk '{print $1}')
    _err_bytes=$(wc -c < "$_err_f" | awk '{print $1}')

    if [ "$_rc" -ne 0 ]; then
        err "命令返回非零退出码: exit=$_rc (NeoServer 将报错且不回退内置采集)"
        if [ "$_err_bytes" -gt 0 ]; then cat "$_err_f" >&2; fi
        rm -rf "$_vtmp_dir"
        return 1
    fi
    ok "退出码检查通过 (exit=0, 耗时约 ${_elapsed}s)"

    if [ "$_err_bytes" -gt 0 ]; then
        warn "stderr 非空 (${_err_bytes} bytes) — 部分 SSH 会话合并 stderr/stdout 会污染 JSON！"
        cat "$_err_f" >&2
    else
        ok "stderr 静默度检查通过 (0 bytes)"
    fi

    if [ "$_bytes" -le 2 ] || [ "$_bytes" -gt 2097152 ]; then
        err "stdout 字节数越界: $_bytes bytes (允许范围 1..2097152)"
        rm -rf "$_vtmp_dir"
        return 1
    fi
    ok "载荷体积检查通过 (${_bytes} bytes <= 2 MiB)"

    _val_script="$LIB_DIR/validator/validate_metrics.py"
    [ -r "$_val_script" ] || _val_script="$ASSETS_DIR/validator/validate_metrics.py"

    if [ "$HAS_PYTHON3" = "1" ] && [ -r "$_val_script" ]; then
        if python3 "$_val_script" "$_out_f"; then
            ok "NeoServer JSON v1 全量 Schema 与不变量校验通过！"
        else
            err "JSON v1 Schema 校验未通过，请查看上方精确报错字段！"
            rm -rf "$_vtmp_dir"
            return 1
        fi
    else
        # Zero-dependency fallback sanity check (starts with {, ends with }, contains "version":1)
        if grep -q '"version":1' "$_out_f" && head -c 1 "$_out_f" | grep -q '{'; then
            ok "基础 JSON 结构检查通过（未检测到 Python3，跳过深度 Schema 校验）"
        else
            err "输出不像是合法 NeoServer JSON v1 对象"
            rm -rf "$_vtmp_dir"
            return 1
        fi
    fi

    if [ "$_is_gateway" = "1" ]; then
        set +e
        "$_cmd_path" "__neoserver_unknown_target_probe__" > "$_vtmp_dir/unk.out" 2> "$_vtmp_dir/unk.err"
        _unk_rc=$?
        set -e
        _unk_out_bytes=$(wc -c < "$_vtmp_dir/unk.out" | awk '{print $1}')
        if [ "$_unk_rc" -ne 0 ] && [ "$_unk_out_bytes" -eq 0 ]; then
            ok "网关防串机红线检查通过 (未知目标返回 exit=$_unk_rc 且 stdout=0 bytes)"
        else
            err "网关防串机检查失败！未知目标必须返回非零且零 stdout (got exit=$_unk_rc, stdout=${_unk_out_bytes}B)"
            rm -rf "$_vtmp_dir"
            return 1
        fi
    fi

    rm -rf "$_vtmp_dir"
    return 0
}

# ==============================================================================
# Flow 1: Single-Server Deployment
# ==============================================================================
flow_single_server() {
    hr
    printf '%s[模式 1] 单机模式部署（标准 Linux / BusyBox / 路由器 / NAS / macOS）%s\n' "$C_BOLD" "$C_RESET"
    hr

    if [ -z "$INSTALL_STRATEGY" ]; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            [ "$IS_ROOT" = "1" ] && INSTALL_STRATEGY="system" || INSTALL_STRATEGY="user"
        else
            printf '请选择 neoserver_metrics 安装形态:\n'
            printf '  1) 系统全局 PATH (/usr/local/bin 或 /opt/bin，需 root)\n'
            printf '  2) 用户级 PATH (~/.local/bin + NeoServer Startup Script 扩展 PATH，免 root)\n'
            printf '  3) 纯 Startup Script Shell 函数（不落盘可执行文件，仅输出函数片段）\n'
            _def_st=1
            if [ "$IS_ROOT" = "0" ]; then _def_st=2; fi
            _st_choice=$(prompt_val "选择 [1-3]" "$_def_st")
            case "$_st_choice" in
                1) INSTALL_STRATEGY="system" ;;
                2) INSTALL_STRATEGY="user" ;;
                3) INSTALL_STRATEGY="function" ;;
                *) INSTALL_STRATEGY="user" ;;
            esac
        fi
    fi

    detect_default_paths "$INSTALL_STRATEGY"

    if [ "$NON_INTERACTIVE" = "0" ]; then
        printf '\n请选择指标采集引擎:\n'
        printf '  1) 自动探测 (推荐：存在 Python3>=3.8 用增强版，否则纯 POSIX sh/awk)\n'
        printf '  2) 强制纯 POSIX sh/awk（零外部依赖，适合 BusyBox / OpenWrt / 路由器 / NAS）\n'
        printf '  3) 强制 Python3 增强版（支持磁盘 I/O 等待、inode、全协议栈、NVIDIA GPU、macOS）\n'
        _eng_c=$(prompt_val "选择 [1-3]" "1")
        case "$_eng_c" in
            1) ENGINE="auto" ;;
            2) ENGINE="posix" ;;
            3) ENGINE="python" ;;
        esac

        CACHE_DIR=$(prompt_val "缓存目录" "$CACHE_DIR")
        INTERVAL=$(prompt_val "后台采集间隔 (秒)" "$INTERVAL")
        MAX_AGE=$(prompt_val "缓存过期告警阈值 (秒, 0表示关闭)" "$MAX_AGE")
        if prompt_yesno "缓存超期时是否严格返回非零退出码 (默认否，保留最后合法样本并仅记告警日志)?" "n"; then
            STRICT_MAX_AGE=1
        else
            STRICT_MAX_AGE=0
        fi

        printf '\n请选择后台调度方式:\n'
        printf '  1) 自动探测 (systemd -> cron -> 后台守护)\n'
        printf '  2) systemd timer\n'
        printf '  3) cron (含亚分钟微循环)\n'
        printf '  4) 轻量 POSIX 后台守护进程 (适合 BusyBox/无cron 容器)\n'
        printf '  5) 暂不安装调度器（仅执行一次采样并生成命令）\n'
        _sc_c=$(prompt_val "选择 [1-5]" "1")
        case "$_sc_c" in
            1) SCHEDULER="auto" ;;
            2) SCHEDULER="systemd" ;;
            3) SCHEDULER="cron" ;;
            4) SCHEDULER="daemon" ;;
            5) SCHEDULER="none" ;;
        esac
    fi

    # Resolve effective collector engine
    EFFECTIVE_ENGINE="$ENGINE"
    if [ "$EFFECTIVE_ENGINE" = "auto" ]; then
        if [ "$HAS_PYTHON3" = "1" ]; then
            EFFECTIVE_ENGINE="python"
        else
            EFFECTIVE_ENGINE="posix"
        fi
    fi
    if [ "$EFFECTIVE_ENGINE" = "python" ] && [ "$HAS_PYTHON3" != "1" ]; then
        warn "未检测到 Python >= 3.8，自动降级为纯 POSIX sh/awk 采集引擎。"
        EFFECTIVE_ENGINE="posix"
    fi
    if [ "$EFFECTIVE_ENGINE" = "posix" ] && [ "$OS_KERNEL" = "Darwin" ]; then
        if [ "$HAS_PYTHON3" = "1" ]; then
            warn "macOS 无 /proc，自动切换至 Python3 macOS 采集引擎。"
            EFFECTIVE_ENGINE="python"
        else
            err "macOS 环境需要 Python3 以采集 sysctl/vm_stat 指标。"
            return 1
        fi
    fi

    info "开始安装单机组件 (策略=$INSTALL_STRATEGY, 引擎=$EFFECTIVE_ENGINE)..."
    install_core_assets

    STATE_DIR="$CACHE_DIR/state"
    CACHE_FILE="$CACHE_DIR/latest.json"
    LOG_FILE="$CACHE_DIR/collector.log"
    mkdir -p "$STATE_DIR"

    # Write unified collector runner script
    RUNNER="$LIB_DIR/run-single-collector.sh"
    _q_cache=$(sh_quote "$CACHE_FILE")
    _q_state=$(sh_quote "$STATE_DIR")
    if [ "$EFFECTIVE_ENGINE" = "python" ]; then
        _q_py=$(sh_quote "$LIB_DIR/collectors/collect_python.py")
        cat > "$RUNNER" <<EOF
#!/bin/sh
set -eu
exec python3 $_q_py -o $_q_cache -s $_q_state --validate
EOF
    else
        _q_sh=$(sh_quote "$LIB_DIR/collectors/collect_posix.sh")
        if [ "$HAS_PYTHON3" = "1" ] && [ -r "$LIB_DIR/validator/validate_metrics.py" ]; then
            _q_val=$(sh_quote "python3 $LIB_DIR/validator/validate_metrics.py")
            cat > "$RUNNER" <<EOF
#!/bin/sh
set -eu
exec sh $_q_sh -o $_q_cache -s $_q_state --validator $_q_val
EOF
        else
            cat > "$RUNNER" <<EOF
#!/bin/sh
set -eu
exec sh $_q_sh -o $_q_cache -s $_q_state
EOF
        fi
    fi
    chmod 0755 "$RUNNER"

    # Run initial collection immediately
    info "执行首次指标采样并原子落盘至 $CACHE_FILE ..."
    "$RUNNER"
    ok "首次采样完成！"

    # Install neoserver_metrics command (unless pure function mode)
    CMD_TARGET="$BIN_DIR/neoserver_metrics"
    if [ "$INSTALL_STRATEGY" != "function" ]; then
        write_single_reader "$CMD_TARGET" "$CACHE_FILE" "$LOG_FILE"
        ok "已安装命令: $CMD_TARGET"
    fi

    # Save install manifest for uninstall & config export
    cat > "$CONFIG_DIR/install.env" <<EOF
DEPLOY_MODE='single'
INSTALL_STRATEGY=$(sh_quote "$INSTALL_STRATEGY")
EFFECTIVE_ENGINE=$(sh_quote "$EFFECTIVE_ENGINE")
BIN_DIR=$(sh_quote "$BIN_DIR")
LIB_DIR=$(sh_quote "$LIB_DIR")
CACHE_DIR=$(sh_quote "$CACHE_DIR")
CONFIG_DIR=$(sh_quote "$CONFIG_DIR")
STATE_DIR=$(sh_quote "$STATE_DIR")
CACHE_FILE=$(sh_quote "$CACHE_FILE")
SCHEDULER=$(sh_quote "$SCHEDULER")
EOF

    install_scheduler_single "$SCHEDULER" "$RUNNER" "$STATE_DIR" "$LOG_FILE"

    # Run verification
    _test_name="${SERVER_NAME:-My Server}"
    if [ "$INSTALL_STRATEGY" != "function" ]; then
        run_verification "$CMD_TARGET" "$_test_name" 0
    else
        info "纯 Startup Script 函数模式校验缓存文件: $CACHE_FILE"
        if [ "$HAS_PYTHON3" = "1" ]; then
            python3 "$LIB_DIR/validator/validate_metrics.py" "$CACHE_FILE"
            ok "缓存文件 JSON v1 校验通过！"
        fi
    fi

    print_app_config_sheet
}

# ==============================================================================
# Flow 2: Multi-Target SSH Gateway Deployment
# ==============================================================================
flow_gateway() {
    hr
    printf '%s[模式 2] 多机 SSH 网关代理模式部署（单网关代理多台异构目标）%s\n' "$C_BOLD" "$C_RESET"
    printf '%s注意: 网关仅路由仪表盘指标；终端/SFTP/容器/进程/vnStat 仍连网关本机。%s\n' "$C_YELLOW" "$C_RESET"
    hr

    if [ -z "$INSTALL_STRATEGY" ]; then
        [ "$IS_ROOT" = "1" ] && INSTALL_STRATEGY="system" || INSTALL_STRATEGY="user"
    fi
    detect_default_paths "$INSTALL_STRATEGY"

    if [ "$NON_INTERACTIVE" = "0" ]; then
        BIN_DIR=$(prompt_val "网关 neoserver_metrics 安装目录" "$BIN_DIR")
        CACHE_DIR=$(prompt_val "网关缓存根目录" "$CACHE_DIR")
        CONFIG_DIR=$(prompt_val "网关配置目录 (存放 targets.tsv / tokens.tsv)" "$CONFIG_DIR")
        MAX_AGE=$(prompt_val "目标样本过期告警阈值 (秒, 0=关闭)" "$MAX_AGE")
        if prompt_yesno "目标样本超期时是否严格返回非零退出码?" "n"; then
            STRICT_MAX_AGE=1
        else
            STRICT_MAX_AGE=0
        fi
    fi

    install_core_assets
    TARGETS_CACHE_DIR="$CACHE_DIR/targets"
    TARGETS_FILE="$CONFIG_DIR/targets.tsv"
    TOKENS_FILE="$CONFIG_DIR/tokens.tsv"
    LOG_FILE="$CACHE_DIR/gateway.log"
    mkdir -p "$TARGETS_CACHE_DIR"

    if [ ! -f "$TARGETS_FILE" ]; then
        cat > "$TARGETS_FILE" <<'EOF'
# NeoServer Custom Metrics Gateway Target Registry (TAB-separated)
# Columns: server_name<TAB>slug<TAB>mode<TAB>endpoint<TAB>notes
# Modes  : ssh_pull | http_push | external
EOF
    fi
    if [ ! -f "$TOKENS_FILE" ]; then
        cat > "$TOKENS_FILE" <<'EOF'
# Per-target Bearer tokens for gateway_push_server.py (TAB-separated)
# Columns: slug<TAB>token
EOF
        chmod 0600 "$TOKENS_FILE"
    fi

    upsert_target_atomic() {
        _ut_name="$1"; _ut_slug="$2"; _ut_mode="$3"; _ut_ep="$4"; _ut_note="$5"
        _ut_tmp="${TARGETS_FILE}.tmp.$$"
        {
            NSM_N="$_ut_name" NSM_S="$_ut_slug" awk -F'\t' '
                BEGIN { n = ENVIRON["NSM_N"]; s = ENVIRON["NSM_S"] }
                /^#/ || /^$/ { print; next }
                $1 != n && $2 != s { print }
            ' "$TARGETS_FILE"
            printf '%s\t%s\t%s\t%s\t%s\n' "$_ut_name" "$_ut_slug" "$_ut_mode" "$_ut_ep" "$_ut_note"
        } > "$_ut_tmp"
        chmod 0644 "$_ut_tmp" 2>/dev/null || true
        mv -f "$_ut_tmp" "$TARGETS_FILE"
    }

    upsert_token_atomic() {
        _uk_slug="$1"; _uk_tok="$2"
        _uk_tmp="${TOKENS_FILE}.tmp.$$"
        {
            NSM_S="$_uk_slug" awk -F'\t' '
                BEGIN { s = ENVIRON["NSM_S"] }
                /^#/ || /^$/ { print; next }
                $1 != s { print }
            ' "$TOKENS_FILE"
            printf '%s\t%s\n' "$_uk_slug" "$_uk_tok"
        } > "$_uk_tmp"
        chmod 0600 "$_uk_tmp"
        mv -f "$_uk_tmp" "$TOKENS_FILE"
    }

    delete_target_atomic() {
        _dt_slug="$1"
        _dt_tmp1="${TARGETS_FILE}.tmp.$$"
        _dt_tmp2="${TOKENS_FILE}.tmp.$$"
        NSM_S="$_dt_slug" awk -F'\t' '
            BEGIN { s = ENVIRON["NSM_S"] }
            /^#/ || /^$/ { print; next }
            $2 != s { print }
        ' "$TARGETS_FILE" > "$_dt_tmp1"
        chmod 0644 "$_dt_tmp1" 2>/dev/null || true
        mv -f "$_dt_tmp1" "$TARGETS_FILE"

        NSM_S="$_dt_slug" awk -F'\t' '
            BEGIN { s = ENVIRON["NSM_S"] }
            /^#/ || /^$/ { print; next }
            $1 != s { print }
        ' "$TOKENS_FILE" > "$_dt_tmp2"
        chmod 0600 "$_dt_tmp2"
        mv -f "$_dt_tmp2" "$TOKENS_FILE"
    }

    # Append CLI targets atomically if provided
    if [ -n "$CLI_TARGETS" ]; then
        _old_ifs="$IFS"
        IFS='
'
        for _entry in $CLI_TARGETS; do
            _t_name=$(printf '%s' "$_entry" | awk -F'|' '{print $1}')
            _t_slug=$(printf '%s' "$_entry" | awk -F'|' '{print $2}')
            _t_mode=$(printf '%s' "$_entry" | awk -F'|' '{print $3}')
            _t_ep=$(printf '%s' "$_entry" | awk -F'|' '{print $4}')
            if [ -z "$_t_slug" ]; then _t_slug=$(slugify "$_t_name"); fi
            if [ -z "$_t_mode" ]; then _t_mode="http_push"; fi
            if [ -z "$_t_ep" ]; then _t_ep="-"; fi
            upsert_target_atomic "$_t_name" "$_t_slug" "$_t_mode" "$_t_ep" "cli"
            if [ "$_t_mode" = "http_push" ]; then
                _tok=$(gen_token)
                upsert_token_atomic "$_t_slug" "$_tok"
            fi
        done
        IFS="$_old_ifs"
    fi

    # Interactive target manager loop
    if [ "$NON_INTERACTIVE" = "0" ]; then
        while :; do
            printf '\n当前已注册网关目标 (%s):\n' "$TARGETS_FILE"
            awk -F'\t' '!/^#/ && NF>=3 { printf "  - Name=[%s]  slug=%s  mode=%s  endpoint=%s\n", $1, $2, $3, $4; c++ } END { if (!c) print "  (暂无目标)" }' "$TARGETS_FILE"
            printf '\n目标管理操作: [a] 添加/更新目标  [d] 删除目标  [f] 完成配置（双端热查表实时生效）\n'
            _act=$(prompt_val "选择 [a/d/f]" "f")
            case "$_act" in
                a|A)
                    _tn=$(prompt_val "NeoServer 中配置的精确 Server Name (区分大小写与空格)" "Office Router")
                    _def_slug=$(slugify "$_tn")
                    if [ -z "$_def_slug" ]; then _def_slug="target-$(date +%s)"; fi
                    _ts=$(prompt_val "文件标识 slug (仅字母数字._-)" "$_def_slug")
                    printf '数据汇聚方式: 1) http_push (Windows/NAS/主动推送)  2) ssh_pull (网关定时SSH拉取)  3) external (外部脚本/SNMP直写缓存)\n'
                    _mc=$(prompt_val "选择 [1-3]" "1")
                    case "$_mc" in
                        2) _tm="ssh_pull"; _te=$(prompt_val "远端 SSH 地址 (如 root@192.168.1.1)" "root@192.168.1.1") ;;
                        3) _tm="external"; _te="$TARGETS_CACHE_DIR/${_ts}.json" ;;
                        *) _tm="http_push"; _te="POST /api/v1/metrics/${_ts}"; ENABLE_PUSH_SERVER=1 ;;
                    esac
                    upsert_target_atomic "$_tn" "$_ts" "$_tm" "$_te" "interactive"
                    if [ "$_tm" = "http_push" ]; then
                        _tok=$(gen_token)
                        upsert_token_atomic "$_ts" "$_tok"
                        ok "已添加 HTTP Push 目标 [$_tn] -> slug=$_ts, Bearer Token=$_tok（免重启实时生效）"
                    else
                        ok "已添加目标 [$_tn] -> slug=$_ts (mode=$_tm，免重启实时生效)"
                    fi
                    ;;
                d|D)
                    _del_s=$(prompt_val "输入要删除的目标 slug" "")
                    if [ -n "$_del_s" ]; then
                        delete_target_atomic "$_del_s"
                        ok "已移除 slug=$_del_s（免重启实时吊销）"
                    fi
                    ;;
                f|F)
                    break ;;
            esac
        done

        if [ "$HAS_PYTHON3" = "1" ] && [ "$ENABLE_PUSH_SERVER" = "1" ]; then
            PUSH_BIND=$(prompt_val "HTTP Push 服务绑定地址 (建议 127.0.0.1 配反向代理或内网IP)" "$PUSH_BIND")
            PUSH_PORT=$(prompt_val "HTTP Push 服务监听端口" "$PUSH_PORT")
        fi
    fi

    # Install hot-lookup gateway router script (once installed, live-reads targets.tsv)
    CMD_TARGET="$BIN_DIR/neoserver_metrics"
    sh "$LIB_DIR/gateway/render_router.sh" \
        --targets "$TARGETS_FILE" \
        --cache-dir "$TARGETS_CACHE_DIR" \
        --output "$CMD_TARGET" \
        --max-age "$MAX_AGE" \
        --strict-max-age "$STRICT_MAX_AGE" \
        --log-file "$LOG_FILE"
    ok "已安装双端热查表网关路由命令: $CMD_TARGET（后续增删目标无需重渲染、Push服务无需重启）"

    # Generate convenient helper commands for push server & ssh pull
    PUSH_RUNNER="$LIB_DIR/run-gateway-push.sh"
    cat > "$PUSH_RUNNER" <<EOF
#!/bin/sh
set -eu
exec python3 $(sh_quote "$LIB_DIR/gateway/gateway_push_server.py") \\
    --host $(sh_quote "$PUSH_BIND") \\
    --port $PUSH_PORT \\
    --cache-dir $(sh_quote "$TARGETS_CACHE_DIR") \\
    --targets-file $(sh_quote "$TARGETS_FILE") \\
    --tokens-file $(sh_quote "$TOKENS_FILE")
EOF
    chmod 0755 "$PUSH_RUNNER"

    PULL_RUNNER="$LIB_DIR/run-gateway-ssh-pull.sh"
    cat > "$PULL_RUNNER" <<EOF
#!/bin/sh
set -eu
exec sh $(sh_quote "$LIB_DIR/gateway/gateway_ssh_pull.sh") \\
    --targets $(sh_quote "$TARGETS_FILE") \\
    --cache-dir $(sh_quote "$TARGETS_CACHE_DIR") \\
    --collector $(sh_quote "$LIB_DIR/collectors/collect_posix.sh") \\
    --validator $(sh_quote "$LIB_DIR/validator/validate_metrics.py")
EOF
    chmod 0755 "$PULL_RUNNER"

    cat > "$CONFIG_DIR/install.env" <<EOF
DEPLOY_MODE='gateway'
INSTALL_STRATEGY=$(sh_quote "$INSTALL_STRATEGY")
BIN_DIR=$(sh_quote "$BIN_DIR")
LIB_DIR=$(sh_quote "$LIB_DIR")
CACHE_DIR=$(sh_quote "$CACHE_DIR")
CONFIG_DIR=$(sh_quote "$CONFIG_DIR")
TARGETS_CACHE_DIR=$(sh_quote "$TARGETS_CACHE_DIR")
TARGETS_FILE=$(sh_quote "$TARGETS_FILE")
TOKENS_FILE=$(sh_quote "$TOKENS_FILE")
PUSH_BIND=$(sh_quote "$PUSH_BIND")
PUSH_PORT=$PUSH_PORT
EOF

    # Verify anti-fallback safety on unknown server name immediately
    set +e
    "$CMD_TARGET" "__neoserver_unknown_target_probe__" >/dev/null 2>&1
    _probe_rc=$?
    set -e
    if [ "$_probe_rc" -eq 2 ]; then
        ok "网关防串机校验通过：未知 Server Name 稳定返回 exit=2"
    else
        err "网关路由未知目标返回码异常: $_probe_rc (预期 2)"
        return 1
    fi

    print_app_config_sheet
}

# ==============================================================================
# Flow 4: Print NeoServer App Setup Sheet
# ==============================================================================
print_app_config_sheet() {
    if [ -z "$CONFIG_DIR" ]; then
        detect_default_paths
    fi
    if [ -r "$CONFIG_DIR/install.env" ]; then
        # shellcheck disable=SC1090
        . "$CONFIG_DIR/install.env"
    fi

    hr
    printf '%sNeoServer App 配置清单与验证命令%s\n' "$C_BOLD" "$C_RESET"
    hr
    printf '  部署模式 : %s\n' "${DEPLOY_MODE:-unknown}"
    printf '  SSH 用户 : %s\n' "$CUR_USER"

    if [ "${INSTALL_STRATEGY:-}" = "user" ]; then
        printf '\n  %s[必填] 请将以下片段复制到 NeoServer -> Edit Server -> Startup Script (严禁含 exit):%s\n' "$C_YELLOW" "$C_RESET"
        printf '  case ":$PATH:" in *":%s:"*) ;; *) PATH="%s:$PATH"; export PATH ;; esac\n' "$BIN_DIR" "$BIN_DIR"
    elif [ "${INSTALL_STRATEGY:-}" = "function" ]; then
        printf '\n  %s[必填] 请将以下纯函数片段复制到 NeoServer -> Edit Server -> Startup Script (严禁含 exit):%s\n' "$C_YELLOW" "$C_RESET"
        printf '  neoserver_metrics() { cat %s; }\n' "$(sh_quote "${CACHE_FILE:-$CACHE_DIR/latest.json}")"
    else
        printf '\n  PATH 集成: 命令位于 %s/neoserver_metrics（若 SSH 非登录环境 PATH 未包含该目录，可在 Startup Script 添加 PATH 扩展）\n' "$BIN_DIR"
    fi

    if [ "${DEPLOY_MODE:-}" = "gateway" ] && [ -r "${TARGETS_FILE:-}" ]; then
        printf '\n  %s在 NeoServer 中为每个目标新建服务器条目（指向同一台网关，填写各自精确 Name）:%s\n' "$C_CYAN" "$C_RESET"
        awk -F'\t' '!/^#/ && NF>=3 { printf "    * Server Name: '\''%s'\''  (slug=%s, mode=%s)\n", $1, $2, $3 }' "$TARGETS_FILE"
        printf '\n  启动 HTTP Push 接收端: %s\n' "$LIB_DIR/run-gateway-push.sh"
        printf '  手动执行 SSH Pull 汇聚: %s\n' "$LIB_DIR/run-gateway-ssh-pull.sh"
        printf '  手工路由验证命令     : %s/neoserver_metrics '\''<Your Server Name>'\''; echo "exit=$?"\n' "$BIN_DIR"
    else
        printf '\n  手工验证命令: %s/neoserver_metrics '\''My Server'\''; echo "exit=$?"\n' "$BIN_DIR"
    fi

    printf '  排错日志位置: NeoServer App -> Settings -> Logs -> 搜索 "Custom metrics failed"\n'
    hr
}

# ==============================================================================
# Flow 5: Clean Uninstall & Rollback to Built-in Metrics
# ==============================================================================
flow_uninstall() {
    hr
    printf '%s[模式 5] 卸载并平滑回退至 NeoServer 内置采集%s\n' "$C_BOLD" "$C_RESET"
    hr

    if [ -z "$CONFIG_DIR" ]; then
        detect_default_paths
    fi
    if [ -r "$CONFIG_DIR/install.env" ]; then
        # shellcheck disable=SC1090
        . "$CONFIG_DIR/install.env"
    fi

    # 1. Stop systemd timers/services if present
    if [ "$HAS_SYSTEMD" = "1" ]; then
        systemctl disable --now neoserver-metrics-collector.timer >/dev/null 2>&1 || true
        systemctl --user disable --now neoserver-metrics-collector.timer >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/neoserver-metrics-collector.timer /etc/systemd/system/neoserver-metrics-collector.service 2>/dev/null || true
        rm -f "$HOME/.config/systemd/user/neoserver-metrics-collector.timer" "$HOME/.config/systemd/user/neoserver-metrics-collector.service" 2>/dev/null || true
    fi

    # 2. Remove crontab entry tagged # neoserver-metrics
    if [ "$HAS_CRON" = "1" ]; then
        _cur_cron=$(crontab -l 2>/dev/null || true)
        if printf '%s\n' "$_cur_cron" | grep -q '# neoserver-metrics$'; then
            printf '%s\n' "$_cur_cron" | grep -v '# neoserver-metrics$' | crontab - 2>/dev/null || true
            ok "已清理 crontab 定时任务"
        fi
    fi

    # 3. Stop background daemon if PID file exists
    _pid_f="${STATE_DIR:-$CACHE_DIR/state}/collector.pid"
    if [ -r "$_pid_f" ]; then
        _dpid=$(cat "$_pid_f" 2>/dev/null || true)
        if [ -n "$_dpid" ] && kill -0 "$_dpid" 2>/dev/null; then
            kill "$_dpid" 2>/dev/null || true
            ok "已停止后台采集守护进程 (PID $_dpid)"
        fi
        rm -f "$_pid_f"
    fi

    # 4. Remove neoserver_metrics binary
    if [ -n "$BIN_DIR" ] && [ -e "$BIN_DIR/neoserver_metrics" ]; then
        rm -f "$BIN_DIR/neoserver_metrics"
        ok "已移除命令: $BIN_DIR/neoserver_metrics"
    fi

    # 5. Remove installed runtime library scripts
    if [ -n "$LIB_DIR" ] && [ -d "$LIB_DIR" ]; then
        rm -rf "$LIB_DIR"
        ok "已移除运行库目录: $LIB_DIR"
    fi

    # 6. Optionally purge cache & config
    _do_purge="$PURGE_DATA"
    if [ "$NON_INTERACTIVE" = "0" ] && [ "$_do_purge" = "0" ]; then
        if prompt_yesno "是否同时清理缓存与配置目录 ($CACHE_DIR, $CONFIG_DIR)?" "n"; then
            _do_purge=1
        fi
    fi
    if [ "$_do_purge" = "1" ]; then
        if [ -n "$CACHE_DIR" ]; then rm -rf "$CACHE_DIR"; fi
        if [ -n "$CONFIG_DIR" ]; then rm -rf "$CONFIG_DIR"; fi
        ok "已彻底清理缓存与配置目录。"
    fi

    if command -v neoserver_metrics >/dev/null 2>&1; then
        warn "PATH 中仍检测到另一个 neoserver_metrics: $(command -v neoserver_metrics)，请手工检查是否需要一并移除。"
    else
        ok "卸载完成！PATH 中已无 neoserver_metrics，NeoServer 下次刷新将自动恢复内置采集。"
    fi
    info "若之前配置过 Startup Script 纯函数模式，请同步清空 NeoServer App 中的 Startup Script。"
}

# ==============================================================================
# Main Dispatch
# ==============================================================================
if [ "$NON_INTERACTIVE" = "1" ] || [ -n "$ACTION_MODE" ]; then
    case "${ACTION_MODE:-single}" in
        single) flow_single_server ;;
        gateway) flow_gateway ;;
        verify)
            detect_default_paths "$INSTALL_STRATEGY"
            _is_gw=0
            if [ -r "$CONFIG_DIR/install.env" ]; then
                # shellcheck disable=SC1090
                . "$CONFIG_DIR/install.env"
                if [ "${DEPLOY_MODE:-}" = "gateway" ]; then _is_gw=1; fi
            fi
            run_verification "$BIN_DIR/neoserver_metrics" "${SERVER_NAME:-My Server}" "$_is_gw"
            ;;
        config) print_app_config_sheet ;;
        uninstall) flow_uninstall ;;
        *) err "未知 --mode: $ACTION_MODE"; usage; exit 2 ;;
    esac
    exit 0
fi

# Interactive TUI Menu Loop
show_env_banner
while :; do
    printf '\n请选择操作:\n'
    printf '  %s1)%s 部署 / 更新 单机模式 (Standard Linux / BusyBox / 路由器 / NAS / macOS)\n' "$C_BOLD" "$C_RESET"
    printf '  %s2)%s 部署 / 管理 多机 SSH 网关代理模式 (统一代理多台异构节点)\n' "$C_BOLD" "$C_RESET"
    printf '  %s3)%s 端到端健康检查与 JSON v1 合规验收\n' "$C_BOLD" "$C_RESET"
    printf '  %s4)%s 导出 NeoServer App 配置清单 (Server Name / Startup Script)\n' "$C_BOLD" "$C_RESET"
    printf '  %s5)%s 彻底卸载并回退至 NeoServer 内置采集\n' "$C_BOLD" "$C_RESET"
    printf '  %s0)%s 退出\n' "$C_BOLD" "$C_RESET"
    _choice=$(prompt_val "请输入编号 [0-5]" "1")
    case "$_choice" in
        1) flow_single_server ;;
        2) flow_gateway ;;
        3)
            detect_default_paths
            if [ -r "$CONFIG_DIR/install.env" ]; then
                # shellcheck disable=SC1090
                . "$CONFIG_DIR/install.env"
            fi
            _cpath=$(prompt_val "neoserver_metrics 路径" "${EXISTING_CMD:-$BIN_DIR/neoserver_metrics}")
            _sn=$(prompt_val "模拟传入的 NeoServer Server Name (\$1)" "${SERVER_NAME:-My Server}")
            _gw=0
            if [ "${DEPLOY_MODE:-}" = "gateway" ]; then _gw=1; fi
            run_verification "$_cpath" "$_sn" "$_gw" || true
            ;;
        4) print_app_config_sheet ;;
        5) flow_uninstall ;;
        0|q|Q) info "已退出向导。"; exit 0 ;;
        *) warn "无效选项: $_choice" ;;
    esac
done
