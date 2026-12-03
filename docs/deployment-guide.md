# NeoServer Custom Metrics 完整部署方案手册

本文档基于 MakerNeo 官方规范 [NeoServer Custom Metrics: the `neoserver_metrics` JSON Protocol](https://www.makerneo.com/en/manual/neoserver/custom-metrics.html)（协议版本 `v1`），系统给出单机与多机 SSH 网关代理模式的生产部署架构、安全加固规范、校验清单、故障排查矩阵与回退方案。

> 交互式可视化指南：直接在浏览器中打开 [`docs/architecture-flow.html`](./architecture-flow.html)，体验单机/网关全链路架构探索、8 种核心状态流转与故障仿真、原子落盘并发时序演示及 JSON v1 实时校验沙箱。

---

## 1. 协议核心契约速查

| 维度 | 官方规则 | 本方案落地保障 |
| :--- | :--- | :--- |
| **命令发现** | SSH 用户 `PATH` 中的 `neoserver_metrics` 可执行文件，或由 **Startup Script** 定义的同名函数 | 支持三种安装形态：系统全局 `PATH`、用户态 `PATH`+Startup Script、纯 Startup Script 函数 |
| **参数传递** | `$1` 为 NeoServer 中填写的服务器 **Name**（非主机名或 IP）；含空格/引号/中文/元字符时原样作为单参数 | 网关路由由 `gateway/render_router.sh` 安装固定 POSIX 热查表脚本（`ENVIRON` + `awk -F'\t'` 实时查 `targets.tsv`，严禁 `eval`，增删目标零重渲染） |
| **输出契约** | `stdout` 仅输出单个 UTF-8 JSON 对象，≤ 2 MiB；诊断信息仅写 `stderr` 或独立日志 | 读取器仅做 `exec cat`，正常路径 `stderr` 亦保持 0 字节（防 SSH 合并流污染 JSON） |
| **退出码与回退** | `0` 成功；命令不存在→内置采集；命令存在但非零/解析失败/Schema 违例→**UI 报错且绝不回退** | 发版前经 `validator/validate_metrics.py` 强门禁校验，脏样本不覆盖健康缓存 |
| **首次刷新准确度** | CPU/网速直接按 JSON 给定值渲染，不与前一样本做差 | 双引擎采集器冷启动自动执行短窗双快照差分，首次刷新即准确 |
| **原子落盘** | 先写临时文件再 `mv` 覆盖，防止读到半写入文件 | 所有采集器与网关接收端均采用同目录 `.tmp` + `fsync`/`chmod` + 原子 `mv`/`os.replace` |
| **时间戳单调性** | 新样本递增；复读相同缓存合法，但时间戳倒退可能导致 iOS 历史图丢点 | 采集器内置单调时间戳护栏：`ts = max(now, prev_ts + 0.001)` |

---

## 2. 拓扑一：单机直连模式部署

适用场景：OpenWrt / ASUSWRT-Merlin 路由器、BusyBox、群晖/威联通 NAS、精简 Linux 容器/主机、标准 Linux（含 NVIDIA GPU）及 macOS。

### 2.1 一键交互式部署（推荐）
```bash
# 方式 A：在仓库内执行
sh deploy.sh

# 方式 B：将单文件独立包上传到目标主机（无需 git / python / base64）
sh dist/neoserver-metrics-deploy.sh
```
按菜单选择 `1) 部署 / 更新 单机模式`，向导会自动探测操作系统、BusyBox 特征、Python 3 版本、调度器与 root 权限。

### 2.2 非交互自动化部署示例

**场景 1：路由器 / BusyBox / OpenWrt / NAS（零依赖纯 POSIX 引擎 + 后台守护）**
```bash
sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode single \
  --install-strategy system \
  --engine posix \
  --scheduler daemon \
  --interval 15 \
  --server-name 'Office Router'
```

**场景 2：标准 Ubuntu / Debian / CentOS 服务器（Python3 增强引擎 + systemd timer）**
```bash
sudo sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode single \
  --install-strategy system \
  --engine python \
  --scheduler systemd \
  --interval 10 \
  --server-name 'Prod Web 01'
```

**场景 3：无 root 权限普通用户（用户态 PATH + NeoServer Startup Script）**
```bash
sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode single \
  --install-strategy user \
  --engine auto \
  --scheduler cron \
  --interval 15 \
  --server-name 'Shared Host'
```
并在 NeoServer App → **Edit Server → Startup Script** 中填入（严禁包含 `exit`）：
```sh
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH"; export PATH ;; esac
```

---

## 3. 拓扑二：多机 SSH 网关代理模式部署

适用场景：一台具备公网/内网可达性的 POSIX SSH 网关，统一代理多台无法直连或非 POSIX 机器（如 Windows 主机、局域网路由器、内网 NAS、无 SSH 的 SNMP 设备）。

> **官方能力边界（务必知晓）**：网关模式**仅路由仪表盘监控指标**；NeoServer 的终端（Terminal）、SFTP 文件浏览、Docker/Podman 容器管理、进程列表与 vnStat 历史仍直连网关本机。

### 3.1 网关初始化与目标注册
在网关机上运行 `sh dist/neoserver-metrics-deploy.sh` 选择 `2) 多机 SSH 网关代理模式`，或通过 CLI 自动化注册：
```bash
sudo sh dist/neoserver-metrics-deploy.sh --non-interactive \
  --mode gateway \
  --install-strategy system \
  --enable-push-server \
  --push-bind 127.0.0.1 \
  --push-port 9108 \
  --add-target 'Office Router|office-router|ssh_pull|root@192.168.1.1' \
  --add-target 'Windows Workstation|win-pc|http_push|-' \
  --add-target 'Home NAS|home-nas|external|-'
```

### 3.2 三种目标数据汇聚方式
1. **SSH Pull（内网 POSIX 主机无代理拉取）**：
   - 配置网关免密 SSH 私钥到目标机，定时执行 `/usr/local/lib/neoserver-metrics/run-gateway-ssh-pull.sh`（可加入 `systemd timer` 或 `cron`）。
   - 网关经 stdin 将 `collect_posix.sh` 流式送入目标机执行，本地校验 Schema v1 后原子写入 `/var/lib/neoserver-metrics/targets/<slug>.json`。
2. **HTTP Push（Windows / 跨网段 / 容器 / 自定义 Agent）**：
   - 在网关启动 `gateway_push_server.py`（建议使用 `templates/systemd/neoserver-metrics-gateway-push.service` 托管，公网暴露时前置 Nginx/Caddy 提供 HTTPS）。
   - 查看每目标独立 Token：`/etc/neoserver-metrics/tokens.tsv`（权限 `0600`）。
   - **Windows 客户端定时推送**：在 Windows 计划任务（Task Scheduler）中每 15~30 秒运行 [`gateway/push_client_windows.ps1`](../gateway/push_client_windows.ps1)：
     ```powershell
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\neoserver\push_client_windows.ps1 `
       -GatewayUrl "https://gw.example.com/api/v1/metrics/win-pc" `
       -BearerToken "<TOKENS_TSV_中对应Token>"
     ```
   - **Linux/通用客户端推送**：
     ```bash
     sh collect_posix.sh -o - | curl -fsS -X POST \
       -H "Authorization: Bearer <TOKEN>" \
       -H "Content-Type: application/json" \
       --data-binary @- \
       "https://gw.example.com/api/v1/metrics/home-nas"
     ```
3. **External / SNMP / 监控 API 适配**：外部脚本转换生成符合 JSON v1 的文档后，写入同目录 `.tmp` 文件并 `mv -f` 覆盖 `/var/lib/neoserver-metrics/targets/<slug>.json`。

### 3.3 NeoServer App 侧配置与零重启动态增删
为每台受控目标在 NeoServer 中**分别新增一个服务器条目**：
- **Host / Port / Username / Auth**：全部填写**同一台 SSH 网关**的凭据；
- **Name**：精确填写注册表 `targets.tsv` 中对应的 `server_name`（**严格区分大小写与空格**）。

**双端热查表特性（免提前规划数量、免重启）**：
- **SSH 路由端**：安装好的 `neoserver_metrics` 在每次调用时实时读取 `targets.tsv`（支持运行时重名与非法 `slug` 防护），新增/改名/移除主机**无需重新渲染 `neoserver_metrics`**。
- **HTTP Push 端**：`gateway_push_server.py` 按 `(inode, mtime_ns, size)` 自动热加载 `targets.tsv` 与 `tokens.tsv`，新增目标或吊销 Token **无需重启 Push 服务**。
- 如后续在 App 中改名或新增主机，随时运行 `sh deploy.sh`（或 `--mode gateway --add-target ...`）原子更新注册表即可实时生效。

---

## 4. 安全加固建议

1. **最小权限 SSH 账号**：为 NeoServer 监控创建专用只读用户，仅授予读取 `/var/lib/neoserver-metrics`（`0644`）与执行 `neoserver_metrics`（`0755`）的权限；采集器以独立服务账号运行并仅对缓存目录与状态目录有写权限（见 `systemd` 模板的 `ProtectSystem=strict` / `NoNewPrivileges=yes`）。
2. **防串机与防注入红线**：网关路由器绝不回退本机指标，未知 `$1` 必返回 `exit 2`；使用 `deploy.sh --mode verify` 自动探测防串机行为。
3. **HTTP Push 鉴权与传输加密**：`tokens.tsv` 保持 `0600` 权限，每目标独立高熵 Token 定期轮换；非可信网络务必前置 TLS（HTTPS），避免明文传输 Bearer Token。

---

## 5. 故障排查矩阵

| 现象 / NeoServer Logs 报错 | 根因定位 | 排查与修复命令 |
| :--- | :--- | :--- |
| 仪表盘仍显示内置指标，未生效 | SSH 非登录会话 `PATH` 找不到 `neoserver_metrics` 或 Startup Script 未生效 | 用同 SSH 用户执行 `command -v neoserver_metrics`；检查 Startup Script（严禁含 `exit`） |
| `Custom metrics failed: command exited with status 2` | 网关模式 Server Name 未匹配（大小写/空格差异） | 比对 App 中 Name 与 `targets.tsv`，手工执行 `neoserver_metrics '<Name>'; echo $?` |
| `Custom metrics failed: command exited with status 3` | 目标缓存文件尚未生成或无读权限 | 检查采集器日志与 `/var/lib/neoserver-metrics/` 文件权限（`0644`） |
| `Custom metrics failed: invalid JSON` | Startup Script / `.bashrc` / MOTD 输出杂音，或 SSH 合并 `stderr` 污染 `stdout` | 执行 `sh deploy.sh --mode verify --server-name '<Name>'` 检查 `stderr` 是否严格为 0 字节 |
| `metrics.disks[x].usedBytes is out of range` 或重名拒收 | 磁盘设备名重复、容量不变量超界或内存 `used+buffer+cache > total` | 运行 `python3 validator/validate_metrics.py /var/lib/neoserver-metrics/latest.json` 精确定位 |
| 某个磁盘未显示 | 可能在 NeoServer UI 中被 **Select Disk** 隐藏（JSON 磁盘不做自动过滤） | 先查 JSON `disks[]`，再长按卡片 → **Select Disk** 勾选对应磁盘 |
| 概览卡片显示了错误的网卡 | `defaultInterface` 与 App 手动指定的 **Default Network Interface** 冲突 | App 手工指定值存在时优先于 JSON；检查两者一致 |
| iOS 历史图缺段/丢点 | 样本 `timestamp` 倒退（NTP 回拨或旧文件覆盖） | 使用本项目采集器（内置单调时间戳护栏），并用 `--prev-timestamp` 检查 |

---

## 6. 一键卸载与平滑回退至内置采集

```bash
# 保留配置与历史日志，仅移除命令与后台定时任务
sh deploy.sh --non-interactive --mode uninstall

# 彻底清理包含缓存与配置在内的全部文件
sh deploy.sh --non-interactive --mode uninstall --purge-data
```
卸载完成后，确保 `command -v neoserver_metrics` 无输出（若曾配置 Startup Script 纯函数模式，同步清空 Startup Script），NeoServer 下次下拉刷新即自动恢复内置采集。
