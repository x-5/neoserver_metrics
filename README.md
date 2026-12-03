# neoserver_metrics

基于 [NeoServer Custom Metrics JSON v1 协议](https://www.makerneo.com/en/manual/neoserver/custom-metrics.html) 构建的**全链路部署方案、双引擎采集器、多机 SSH 网关套件、严格 Schema 校验器、交互式部署向导（含单文件独立分发包）与交互式架构状态流转图**。

## 核心特性

- **双拓扑完整支持**
  - **单机直连模式**：支持标准 Linux、macOS 以及 BusyBox / OpenWrt / ASUSWRT-Merlin / Synology NAS 等轻量无 Python 环境；提供系统全局 `PATH`、用户态 `PATH + Startup Script`、纯 Shell 函数三种安装形态。
  - **多机 SSH 网关代理模式**：单台 POSIX SSH 网关统一纳管多台异构目标（支持内网无代理 **SSH Pull**、带 Bearer Token 鉴权与实时校验的 **HTTP Push**、**Windows PowerShell 推送客户端**及外部 SNMP/API 适配）；**双端热查表设计**（`neoserver_metrics` 经 `ENVIRON` + `awk` 实时查 `targets.tsv`，Push 服务按 `mtime` 自动热加载 `targets.tsv` / `tokens.tsv`），增删主机与吊销 Token **零重渲染、零重启**，未知目标必返 `exit 2` 杜绝串机。
- **双引擎自适应采集**
  - [`collectors/collect_posix.sh`](collectors/collect_posix.sh)：纯 POSIX `sh` + `awk` 零外部依赖采集器（兼容 BusyBox `awk` / `dash` / `mawk` / `gawk`），冷启动短窗差分保证首次刷新即准确。
  - [`collectors/collect_python.py`](collectors/collect_python.py)：Python 3.8+ 纯标准库增强采集器，支持 Linux/macOS、磁盘 I/O（吞吐/IOPS/等待 ms）、inode、完整 14 项网卡计数、4 协议栈统计与可选 NVIDIA GPU。
- **全规则 JSON v1 门禁校验**
  - [`validator/validate_metrics.py`](validator/validate_metrics.py)：完整编码官方文档 2 MiB 上限、UTF-8 4096 字节上限、256 数组上限、数值边界与 `protocols.tcp.maxConn=-1` 唯一负值豁免、磁盘重名/内存不变量/`cores.length == coreCount` 等全部红线。
- **交互式部署向导 + 零依赖单文件分发包**
  - [`deploy.sh`](deploy.sh) 与由 [`scripts/build_standalone.sh`](scripts/build_standalone.sh) 自动打包的 [`dist/neoserver-metrics-deploy.sh`](dist/neoserver-metrics-deploy.sh)（无需 `base64`/`tar`/`gzip`，BusyBox 可直接 `sh` 运行）。
- **交互式全链路架构与状态流转图**
  - [`docs/architecture-flow.html`](docs/architecture-flow.html)：支持离线浏览器打开，包含拓扑探索器、8 场景状态机故障仿真器、原子落盘并发时序滑块与 JSON v1 实时校验沙箱。

## 快速开始

### 1. 交互式部署（推荐）
```bash
# 直接使用单文件独立包（可复制到任意目标机/路由器直接运行）
sh dist/neoserver-metrics-deploy.sh

# 或在仓库根目录运行
sh deploy.sh
```

### 2. 非交互一键部署示例
```bash
# 单机模式（纯 POSIX 零依赖引擎 + 后台守护，适合路由器/BusyBox/NAS）
sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode single --engine posix --scheduler daemon --interval 15

# 多机 SSH 网关模式（添加目标并开启 HTTP Push 配置）
sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode gateway --enable-push-server \
  --add-target 'Office Router|office-router|ssh_pull|root@192.168.1.1' \
  --add-target 'Windows PC|win-pc|http_push|-'
```

### 3. 端到端合规验证与卸载回退
```bash
# 验证退出码、stdout 纯净度、stderr 静默度、<=2MiB 及全量 Schema v1 规则
sh deploy.sh --non-interactive --mode verify --server-name 'Office Router'

# 一键卸载并平滑回退至 NeoServer 内置采集
sh deploy.sh --non-interactive --mode uninstall --purge-data
```

## 仓库目录结构

```text
neoserver_metrics/
├── deploy.sh                          # 交互式部署与运维主脚本 (POSIX sh)
├── dist/
│   └── neoserver-metrics-deploy.sh    # 自动构建的单文件独立分发脚本
├── collectors/
│   ├── collect_posix.sh               # 零依赖纯 POSIX sh/awk 采集器
│   └── collect_python.py              # Python3 增强采集器 (Linux/macOS/GPU)
├── gateway/
│   ├── render_router.sh               # 双端热查表网关路由安装器 (ENVIRON+awk 实时查表 / 可选 --static)
│   ├── gateway_push_server.py         # 网关 HTTP Push 接收守护 (mtime 热加载+Token+校验+原子落盘)
│   ├── gateway_ssh_pull.sh            # 网关无代理 SSH Pull 汇聚脚本
│   └── push_client_windows.ps1        # Windows 目标机 PowerShell 推送客户端
├── validator/
│   └── validate_metrics.py            # 官方 JSON v1 严格 Schema 校验器
├── templates/
│   ├── systemd/                       # 加固版 systemd service/timer 模板
│   ├── cron/collect-loop.sh           # cron 亚分钟采样与 POSIX 守护包装器
│   └── startup-script.sh.tmpl         # 零 exit / 零输出 Startup Script 模板
├── scripts/
│   └── build_standalone.sh            # 单文件分发包构建脚本
├── docs/
│   ├── deployment-guide.md            # 完整部署方案、安全加固与排错手册
│   └── architecture-flow.html         # 交互式全链路架构与状态流转图
└── tests/                             # 全套自动化单元测试与沙箱端到端测试
```

## 构建与测试

```bash
# 重新打包单文件分发脚本
sh scripts/build_standalone.sh

# 运行全套自动化验证
dash -n deploy.sh collectors/collect_posix.sh gateway/render_router.sh gateway/gateway_ssh_pull.sh templates/cron/collect-loop.sh scripts/build_standalone.sh dist/neoserver-metrics-deploy.sh
python3 -m unittest discover -s tests -v
sh tests/test_deploy.sh
```
