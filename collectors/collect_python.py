#!/usr/bin/env python3
"""NeoServer Custom Metrics - Enhanced Python 3 Collector (stdlib-only).

Supports Linux (/proc + /sys + optional GPU) and macOS (sysctl + vm_stat + netstat).
Emits strict NeoServer Custom Metrics JSON v1 and writes atomically via temp file + rename.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

DEFAULT_EXCLUDE_FSTYPES: Set[str] = {
    "tmpfs",
    "devtmpfs",
    "proc",
    "sysfs",
    "cgroup",
    "cgroup2",
    "devpts",
    "mqueue",
    "hugetlbfs",
    "pstore",
    "debugfs",
    "tracefs",
    "securityfs",
    "configfs",
    "fusectl",
    "binfmt_misc",
    "autofs",
    "ramfs",
    "squashfs",
    "nsfs",
    "overlay",
    "tracefs",
}

MAX_PAYLOAD_BYTES = 2 * 1024 * 1024


def _clamp(val: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, val))


def _read_text(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def _run_cmd(cmd: List[str], timeout: float = 3.0) -> str:
    try:
        res = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=timeout,
            check=False,
        )
        return res.stdout if res.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def _load_state(state_path: Path) -> Dict[str, Any]:
    try:
        with open(state_path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_state(state_path: Path, state: Dict[str, Any]) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".state.", dir=str(state_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh)
        os.replace(tmp_path, state_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


def _detect_linux_os() -> str:
    txt = _read_text("/etc/os-release")
    pretty = ""
    name = ""
    for line in txt.splitlines():
        if line.startswith("PRETTY_NAME="):
            pretty = line.split("=", 1)[1].strip().strip('"').strip("'")
        elif line.startswith("NAME="):
            name = line.split("=", 1)[1].strip().strip('"').strip("'")
    if pretty:
        return pretty
    if name:
        return name
    owrt = _read_text("/etc/openwrt_release")
    for line in owrt.splitlines():
        if line.startswith("DISTRIB_DESCRIPTION="):
            val = line.split("=", 1)[1].strip().strip('"').strip("'")
            if val:
                return val
    return f"{platform.system()} {platform.release()}".strip() or "Linux"


def _read_linux_proc_stat() -> Dict[str, List[int]]:
    out: Dict[str, List[int]] = {}
    for line in _read_text("/proc/stat").splitlines():
        parts = line.split()
        if not parts:
            continue
        if parts[0] == "cpu" or re.match(r"^cpu[0-9]+$", parts[0]):
            vals = [int(x) for x in parts[1:11]]
            while len(vals) < 10:
                vals.append(0)
            out[parts[0]] = vals
    return out


def _cpu_pct_from_delta(curr: List[int], prev: Optional[List[int]]) -> Dict[str, float]:
    if not prev or len(prev) < 8:
        return {
            "usagePercent": 0.0,
            "userPercent": 0.0,
            "systemPercent": 0.0,
            "nicePercent": 0.0,
            "idlePercent": 100.0,
            "iowaitPercent": 0.0,
            "irqPercent": 0.0,
            "softirqPercent": 0.0,
            "stealPercent": 0.0,
            "guestPercent": 0.0,
            "guestNicePercent": 0.0,
        }
    deltas = [max(0, curr[i] - prev[i]) for i in range(10)]
    # user, nice, system, idle, iowait, irq, softirq, steal (guest & guest_nice are included in user/nice)
    total = sum(deltas[:8])
    if total <= 0:
        return {
            "usagePercent": 0.0,
            "userPercent": 0.0,
            "systemPercent": 0.0,
            "nicePercent": 0.0,
            "idlePercent": 100.0,
            "iowaitPercent": 0.0,
            "irqPercent": 0.0,
            "softirqPercent": 0.0,
            "stealPercent": 0.0,
            "guestPercent": 0.0,
            "guestNicePercent": 0.0,
        }
    busy = max(0, total - deltas[3] - deltas[4])
    return {
        "usagePercent": round(_clamp(busy * 100.0 / total, 0.0, 100.0), 2),
        "userPercent": round(_clamp(deltas[0] * 100.0 / total, 0.0, 100.0), 2),
        "nicePercent": round(_clamp(deltas[1] * 100.0 / total, 0.0, 100.0), 2),
        "systemPercent": round(_clamp(deltas[2] * 100.0 / total, 0.0, 100.0), 2),
        "idlePercent": round(_clamp(deltas[3] * 100.0 / total, 0.0, 100.0), 2),
        "iowaitPercent": round(_clamp(deltas[4] * 100.0 / total, 0.0, 100.0), 2),
        "irqPercent": round(_clamp(deltas[5] * 100.0 / total, 0.0, 100.0), 2),
        "softirqPercent": round(_clamp(deltas[6] * 100.0 / total, 0.0, 100.0), 2),
        "stealPercent": round(_clamp(deltas[7] * 100.0 / total, 0.0, 100.0), 2),
        "guestPercent": round(_clamp(deltas[8] * 100.0 / total, 0.0, 100.0), 2),
        "guestNicePercent": round(_clamp(deltas[9] * 100.0 / total, 0.0, 100.0), 2),
    }


def _detect_linux_cpu_model() -> Optional[str]:
    for line in _read_text("/proc/cpuinfo").splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        if k.strip().lower() in ("model name", "hardware", "processor", "cpu model"):
            val = v.strip()
            if val:
                return val
    return None


def _detect_linux_cpu_temp() -> Optional[float]:
    candidates: List[Path] = []
    thermal = Path("/sys/class/thermal")
    if thermal.is_dir():
        candidates.extend(sorted(thermal.glob("thermal_zone*/temp")))
    hwmon = Path("/sys/class/hwmon")
    if hwmon.is_dir():
        candidates.extend(sorted(hwmon.glob("hwmon*/temp*_input")))
    for p in candidates:
        raw = _read_text(str(p)).strip()
        if re.match(r"^-?[0-9]+$", raw):
            v = float(raw)
            if v >= 1000:
                v /= 1000.0
            if 0 < v <= 1000:
                return round(v, 1)
    return None


def _read_linux_diskstats() -> Dict[str, Dict[str, int]]:
    res: Dict[str, Dict[str, int]] = {}
    for line in _read_text("/proc/diskstats").splitlines():
        parts = line.split()
        if len(parts) < 14:
            continue
        name = parts[2]
        res[name] = {
            "rio": int(parts[3]),
            "rsec": int(parts[5]),
            "rms": int(parts[6]),
            "wio": int(parts[7]),
            "wsec": int(parts[9]),
            "wms": int(parts[10]),
        }
    return res


def _read_linux_netdev() -> Dict[str, List[int]]:
    res: Dict[str, List[int]] = {}
    for line in _read_text("/proc/net/dev").splitlines():
        if ":" not in line:
            continue
        name, rest = line.split(":", 1)
        name = name.strip()
        parts = rest.split()
        if name and len(parts) >= 16:
            res[name] = [int(x) for x in parts[:16]]
    return res


def _detect_linux_default_iface(valid_ifaces: Set[str]) -> Optional[str]:
    for line in _read_text("/proc/net/route").splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 2 and parts[1] == "00000000" and parts[0] in valid_ifaces:
            return parts[0]
    return None


def _collect_linux_protocols() -> Optional[Dict[str, Dict[str, int]]]:
    snmp_txt = _read_text("/proc/net/snmp")
    if not snmp_txt:
        return None
    mapping = {
        "Ip": (
            "ip",
            {
                "Forwarding": "forwarding",
                "DefaultTTL": "defaultTTL",
                "InReceives": "inReceives",
                "InHdrErrors": "inHdrErrors",
                "InAddrErrors": "inAddrErrors",
                "ForwDatagrams": "forwDatagrams",
                "InUnknownProtos": "inUnknownProtos",
                "InDiscards": "inDiscards",
                "InDelivers": "inDelivers",
                "OutRequests": "outRequests",
                "OutDiscards": "outDiscards",
                "OutNoRoutes": "outNoRoutes",
                "ReasmTimeout": "reasmTimeout",
                "ReasmReqds": "reasmReqds",
                "ReasmOKs": "reasmOKs",
                "ReasmFails": "reasmFails",
                "FragOKs": "fragOKs",
                "FragFails": "fragFails",
                "FragCreates": "fragCreates",
            },
        ),
        "Icmp": (
            "icmp",
            {
                "InMsgs": "inMsgs",
                "InErrors": "inErrors",
                "InCsumErrors": "inCsumErrors",
                "InDestUnreachs": "inDestUnreachs",
                "InTimeExcds": "inTimeExcds",
                "InParmProbs": "inParmProbs",
                "InSrcQuenchs": "inSrcQuenchs",
                "InRedirects": "inRedirects",
                "InEchos": "inEchos",
                "InEchoReps": "inEchoReps",
                "InTimestamps": "inTimestamps",
                "InTimestampReps": "inTimestampReps",
                "InAddrMasks": "inAddrMasks",
                "InAddrMaskReps": "inAddrMaskReps",
                "OutMsgs": "outMsgs",
                "OutErrors": "outErrors",
                "OutCsumErrors": "outCsumErrors",
                "OutDestUnreachs": "outDestUnreachs",
                "OutTimeExcds": "outTimeExcds",
                "OutParmProbs": "outParmProbs",
                "OutSrcQuenchs": "outSrcQuenchs",
                "OutRedirects": "outRedirects",
                "OutEchos": "outEchos",
                "OutEchoReps": "outEchoReps",
                "OutTimestamps": "outTimestamps",
                "OutTimestampReps": "outTimestampReps",
                "OutAddrMasks": "outAddrMasks",
                "OutAddrMaskReps": "outAddrMaskReps",
            },
        ),
        "Tcp": (
            "tcp",
            {
                "RtoAlgorithm": "rtoAlgorithm",
                "RtoMin": "rtoMin",
                "RtoMax": "rtoMax",
                "MaxConn": "maxConn",
                "ActiveOpens": "activeOpens",
                "PassiveOpens": "passiveOpens",
                "AttemptFails": "attemptFails",
                "EstabResets": "estabResets",
                "CurrEstab": "currEstab",
                "InSegs": "inSegs",
                "OutSegs": "outSegs",
                "RetransSegs": "retransSegs",
                "InErrs": "inErrs",
                "OutRsts": "outRsts",
            },
        ),
        "Udp": (
            "udp",
            {
                "InDatagrams": "inDatagrams",
                "NoPorts": "noPorts",
                "InErrors": "inErrors",
                "OutDatagrams": "outDatagrams",
                "RcvbufErrors": "rcvbufErrors",
                "SndbufErrors": "sndbufErrors",
                "InCsumErrors": "inCsumErrors",
                "IgnoredMulti": "ignoredMulti",
            },
        ),
    }

    headers: Dict[str, List[str]] = {}
    result: Dict[str, Dict[str, int]] = {}
    for line in snmp_txt.splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[0].endswith(":"):
            continue
        proto = parts[0][:-1]
        if proto not in mapping:
            continue
        if proto not in headers:
            headers[proto] = parts[1:]
        else:
            out_key, field_map = mapping[proto]
            sec: Dict[str, int] = {}
            for k, v in zip(headers[proto], parts[1:]):
                if k in field_map:
                    try:
                        num = int(v)
                    except ValueError:
                        continue
                    min_allowed = -1 if (out_key == "tcp" and field_map[k] == "maxConn") else 0
                    sec[field_map[k]] = max(min_allowed, min(num, 9_000_000_000_000_000))
            if sec:
                result[out_key] = sec
    return result or None


def _collect_nvidia_gpus() -> List[Dict[str, Any]]:
    if not shutil.which("nvidia-smi"):
        return []
    xml_out = _run_cmd(["nvidia-smi", "-q", "-x"], timeout=4.0)
    if not xml_out.strip():
        return []
    try:
        root = ET.fromstring(xml_out)
    except ET.ParseError:
        return []

    def _txt(node: ET.Element, path: str) -> Optional[str]:
        el = node.find(path)
        if el is None or el.text is None:
            return None
        val = el.text.strip()
        if not val or val.upper() in ("N/A", "NOT SUPPORTED", "[N/A]"):
            return None
        return val

    def _num(val: Optional[str]) -> Optional[float]:
        if not val:
            return None
        m = re.search(r"([0-9]+(?:\.[0-9]+)?)", val)
        return float(m.group(1)) if m else None

    gpus: List[Dict[str, Any]] = []
    for idx, gnode in enumerate(root.findall("gpu")):
        gid = gnode.attrib.get("id") or _txt(gnode, "uuid") or str(idx)
        pname = _txt(gnode, "product_name") or f"NVIDIA GPU {idx}"
        gpu: Dict[str, Any] = {"id": gid, "productName": pname}

        for xml_p, json_k in (
            ("utilization/gpu_util", "usagePercent"),
            ("utilization/encoder_util", "encoderPercent"),
            ("utilization/decoder_util", "decoderPercent"),
            ("fan_speed", "fanPercent"),
        ):
            n = _num(_txt(gnode, xml_p))
            if n is not None:
                gpu[json_k] = round(_clamp(n, 0.0, 100.0), 2)

        temp = _num(_txt(gnode, "temperature/gpu_temp"))
        if temp is not None and 0 < temp <= 1000:
            gpu["temperatureCelsius"] = round(temp, 1)

        mem_tot = _num(_txt(gnode, "fb_memory_usage/total"))
        mem_used = _num(_txt(gnode, "fb_memory_usage/used"))
        if mem_tot is not None and mem_used is not None:
            tot_b = int(mem_tot * 1024 * 1024)
            used_b = min(tot_b, int(mem_used * 1024 * 1024))
            gpu["memory"] = {"totalBytes": tot_b, "usedBytes": used_b}

        pstate = _txt(gnode, "performance_state")
        pdraw = _num(_txt(gnode, "gpu_power_readings/power_draw")) or _num(
            _txt(gnode, "power_readings/power_draw")
        )
        plimit = _num(_txt(gnode, "gpu_power_readings/current_power_limit")) or _num(
            _txt(gnode, "power_readings/power_limit")
        )
        if pstate or pdraw is not None or plimit is not None:
            pwr: Dict[str, Any] = {}
            if pstate:
                pwr["state"] = pstate
            if pdraw is not None:
                pwr["drawWatts"] = round(max(0.0, pdraw), 2)
            if plimit is not None:
                pwr["limitWatts"] = round(max(0.0, plimit), 2)
            gpu["power"] = pwr

        for xml_p, json_k in (
            ("product_brand", "productBrand"),
            ("product_architecture", "productArchitecture"),
            ("serial", "serial"),
            ("uuid", "uuid"),
            ("minor_number", "minorNumber"),
            ("vbios_version", "vbiosVersion"),
            ("multigpu_board", "multigpuBoard"),
            ("board_id", "boardId"),
            ("board_part_number", "gpuPartNumber"),
            ("module_id", "gpuModuleId"),
            ("performance_state", "performanceState"),
        ):
            t = _txt(gnode, xml_p)
            if t:
                gpu[json_k] = t

        procs: List[Dict[str, Any]] = []
        for pnode in gnode.findall("processes/process_info"):
            pid_v = _num(_txt(pnode, "pid"))
            pname_v = _txt(pnode, "process_name")
            if pid_v is not None and pname_v:
                pobj: Dict[str, Any] = {"pid": int(pid_v), "name": pname_v}
                ptype = _txt(pnode, "type")
                if ptype:
                    pobj["type"] = ptype
                umem = _num(_txt(pnode, "used_memory"))
                if umem is not None:
                    pobj["usedMemoryBytes"] = int(umem * 1024 * 1024)
                procs.append(pobj)
                if len(procs) >= 256:
                    break
        if procs:
            gpu["processes"] = procs

        gpus.append(gpu)
        if len(gpus) >= 256:
            break
    return gpus


def _collect_linux(
    state: Dict[str, Any],
    first_delay: float,
    exclude_fstypes: Set[str],
    exclude_ifaces: Set[str],
    include_protocols: bool,
    include_disk_io: bool,
    include_gpus: bool,
    custom_hostname: Optional[str],
    custom_os: Optional[str],
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    if "proc_stat" not in state and first_delay > 0:
        prev_stat = _read_linux_proc_stat()
        prev_net = _read_linux_netdev()
        prev_disk = _read_linux_diskstats()
        prev_mono = time.monotonic()
        time.sleep(first_delay)
    else:
        prev_stat = state.get("proc_stat", {})
        prev_net = state.get("net_dev", {})
        prev_disk = state.get("diskstats", {})
        prev_mono = float(state.get("monotonic", 0.0))

    curr_mono = time.monotonic()
    dt = curr_mono - prev_mono if prev_mono > 0 and curr_mono > prev_mono else 0.0

    curr_stat = _read_linux_proc_stat()
    curr_net = _read_linux_netdev()
    curr_disk = _read_linux_diskstats()

    now_ts = time.time()
    prev_ts = float(state.get("timestamp", 0.0))
    if prev_ts > 0 and now_ts <= prev_ts:
        now_ts = prev_ts + 0.001
    sample_ts = round(now_ts, 3)

    uptime_raw = _read_text("/proc/uptime").split()
    uptime_sec = int(float(uptime_raw[0])) if uptime_raw else 0
    uptime_sec = max(0, min(uptime_sec, 1_000_000_000_000))

    # CPU
    core_keys = sorted(
        [k for k in curr_stat.keys() if k != "cpu"],
        key=lambda x: int(x[3:]),
    )
    core_count = max(1, min(len(core_keys), 65536))
    cpu_obj: Dict[str, Any] = {"coreCount": core_count}
    model = _detect_linux_cpu_model()
    if model:
        cpu_obj["model"] = model
    cpu_obj.update(_cpu_pct_from_delta(curr_stat.get("cpu", [0] * 10), prev_stat.get("cpu")))
    temp = _detect_linux_cpu_temp()
    if temp is not None:
        cpu_obj["temperatureCelsius"] = temp
    if core_keys and len(core_keys) <= 256:
        cpu_obj["cores"] = [
            _cpu_pct_from_delta(curr_stat[k], prev_stat.get(k)) for k in core_keys
        ]

    # Load
    load_obj = None
    load_parts = _read_text("/proc/loadavg").split()
    if len(load_parts) >= 3:
        load_obj = {
            "one": max(0.0, float(load_parts[0])),
            "five": max(0.0, float(load_parts[1])),
            "fifteen": max(0.0, float(load_parts[2])),
        }

    # Memory & Swap
    meminfo: Dict[str, int] = {}
    for line in _read_text("/proc/meminfo").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].endswith(":"):
            meminfo[parts[0][:-1]] = int(parts[1]) * 1024

    m_tot = meminfo.get("MemTotal", 0)
    m_free = meminfo.get("MemFree", 0)
    m_buf = meminfo.get("Buffers", 0)
    m_cache = meminfo.get("Cached", 0) + meminfo.get("SReclaimable", 0)
    m_used = m_tot - m_free - m_buf - m_cache
    if m_used < 0:
        m_used = max(0, m_tot - m_free)
        m_buf = 0
        m_cache = 0
    if m_used + m_buf + m_cache > m_tot:
        rem = max(0, m_tot - m_used)
        if m_buf > rem:
            m_buf = rem
            m_cache = 0
        else:
            m_cache = rem - m_buf
    m_avail = meminfo.get("MemAvailable", m_tot - m_used)
    m_avail = max(0, min(m_tot, m_avail))

    memory_obj = {
        "totalBytes": m_tot,
        "usedBytes": m_used,
        "availableBytes": m_avail,
        "bufferBytes": m_buf,
        "cacheBytes": m_cache,
    }

    swap_obj = None
    s_tot = meminfo.get("SwapTotal", 0)
    if s_tot > 0:
        s_used = max(0, min(s_tot, s_tot - meminfo.get("SwapFree", 0)))
        swap_obj = {"totalBytes": s_tot, "usedBytes": s_used}

    # Disks (from /proc/mounts + os.statvfs, strictly deduplicated by device name)
    disks: List[Dict[str, Any]] = []
    seen_devs: Set[str] = set()
    for line in _read_text("/proc/mounts").splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        dev, mnt, fstype = parts[0], parts[1].replace("\\040", " "), parts[2]
        if fstype in exclude_fstypes or dev in exclude_fstypes:
            continue
        if not dev or not mnt or dev in seen_devs:
            continue
        try:
            st = os.statvfs(mnt)
        except OSError:
            continue
        total_b = st.f_blocks * st.f_frsize
        if total_b <= 0:
            continue
        avail_b = min(total_b, st.f_bavail * st.f_frsize)
        free_b = min(total_b, st.f_bfree * st.f_frsize)
        used_b = max(0, min(total_b, total_b - free_b))
        seen_devs.add(dev)
        used_pct = round(_clamp(used_b * 100.0 / total_b, 0.0, 100.0), 1)
        d_item: Dict[str, Any] = {
            "name": dev,
            "type": fstype,
            "mount": mnt,
            "totalBytes": total_b,
            "usedBytes": used_b,
            "availableBytes": avail_b,
            "usedPercent": used_pct,
        }
        if st.f_files > 0:
            in_used = max(0, min(st.f_files, st.f_files - st.f_ffree))
            d_item["inodes"] = {"total": st.f_files, "used": in_used}

        if include_disk_io:
            bdev = os.path.basename(os.path.realpath(dev)) if dev.startswith("/dev/") else dev
            if bdev in curr_disk:
                cd = curr_disk[bdev]
                io_obj: Dict[str, Any] = {
                    "readBytes": cd["rsec"] * 512,
                    "writeBytes": cd["wsec"] * 512,
                    "readBytesPerSecond": 0.0,
                    "writeBytesPerSecond": 0.0,
                    "readIOPS": 0,
                    "writeIOPS": 0,
                    "readWaitMilliseconds": 0.0,
                    "writeWaitMilliseconds": 0.0,
                }
                if dt > 0 and bdev in prev_disk:
                    pd = prev_disk[bdev]
                    drsec = max(0, cd["rsec"] - pd["rsec"])
                    dwsec = max(0, cd["wsec"] - pd["wsec"])
                    drio = max(0, cd["rio"] - pd["rio"])
                    dwio = max(0, cd["wio"] - pd["wio"])
                    drms = max(0, cd["rms"] - pd["rms"])
                    dwms = max(0, cd["wms"] - pd["wms"])
                    io_obj["readBytesPerSecond"] = round(drsec * 512.0 / dt, 2)
                    io_obj["writeBytesPerSecond"] = round(dwsec * 512.0 / dt, 2)
                    io_obj["readIOPS"] = int(math.floor(drio / dt))
                    io_obj["writeIOPS"] = int(math.floor(dwio / dt))
                    io_obj["readWaitMilliseconds"] = round(drms / drio, 2) if drio > 0 else 0.0
                    io_obj["writeWaitMilliseconds"] = round(dwms / dwio, 2) if dwio > 0 else 0.0
                d_item["io"] = io_obj

        disks.append(d_item)
        if len(disks) >= 256:
            break

    # Network
    ifaces: List[Dict[str, Any]] = []
    valid_iface_names: Set[str] = set()
    for name, vals in curr_net.items():
        if name in exclude_ifaces:
            continue
        rx_rate = 0
        tx_rate = 0
        if dt > 0 and name in prev_net:
            drx = max(0, vals[0] - prev_net[name][0])
            dtx = max(0, vals[8] - prev_net[name][8])
            rx_rate = int(math.floor(drx / dt))
            tx_rate = int(math.floor(dtx / dt))
        valid_iface_names.add(name)
        ifaces.append(
            {
                "name": name,
                "receivedBytes": vals[0],
                "sentBytes": vals[8],
                "receiveBytesPerSecond": rx_rate,
                "sendBytesPerSecond": tx_rate,
                "rxPackets": vals[1],
                "rxErrors": vals[2],
                "rxDrops": vals[3],
                "rxFifo": vals[4],
                "rxFrame": vals[5],
                "rxCompressed": vals[6],
                "rxMulticast": vals[7],
                "txPackets": vals[9],
                "txErrors": vals[10],
                "txDrops": vals[11],
                "txFifo": vals[12],
                "txColls": vals[13],
                "txCarrier": vals[14],
                "txCompressed": vals[15],
            }
        )
        if len(ifaces) >= 256:
            break

    net_obj: Dict[str, Any] = {"interfaces": ifaces}
    if ifaces:
        def_if = _detect_linux_default_iface(valid_iface_names) or ifaces[0]["name"]
        net_obj["defaultInterface"] = def_if

    payload: Dict[str, Any] = {
        "version": 1,
        "timestamp": sample_ts,
        "hostname": custom_hostname or socket.gethostname() or "linux-host",
        "os": custom_os or _detect_linux_os(),
        "uptimeSeconds": uptime_sec,
        "cpu": cpu_obj,
        "memory": memory_obj,
        "disks": disks,
        "network": net_obj,
    }
    if load_obj:
        payload["load"] = load_obj
    if swap_obj:
        payload["swap"] = swap_obj
    if include_protocols:
        protos = _collect_linux_protocols()
        if protos:
            payload["protocols"] = protos
    if include_gpus:
        gpus = _collect_nvidia_gpus()
        if gpus:
            payload["gpus"] = gpus

    new_state = {
        "timestamp": sample_ts,
        "monotonic": curr_mono,
        "proc_stat": curr_stat,
        "net_dev": curr_net,
        "diskstats": curr_disk,
    }
    return payload, new_state


def _collect_macos(
    state: Dict[str, Any],
    exclude_ifaces: Set[str],
    custom_hostname: Optional[str],
    custom_os: Optional[str],
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    now_ts = time.time()
    prev_ts = float(state.get("timestamp", 0.0))
    if prev_ts > 0 and now_ts <= prev_ts:
        now_ts = prev_ts + 0.001
    sample_ts = round(now_ts, 3)

    # OS & Uptime
    sw_prod = _run_cmd(["sw_vers", "-productName"]).strip() or "macOS"
    sw_ver = _run_cmd(["sw_vers", "-productVersion"]).strip()
    os_str = custom_os or f"{sw_prod} {sw_ver}".strip()

    boot_raw = _run_cmd(["sysctl", "-n", "kern.boottime"])
    m_boot = re.search(r"sec\s*=\s*([0-9]+)", boot_raw)
    uptime_sec = max(0, int(time.time()) - int(m_boot.group(1))) if m_boot else 0

    # CPU
    core_raw = _run_cmd(["sysctl", "-n", "hw.ncpu"]).strip()
    core_count = int(core_raw) if core_raw.isdigit() and int(core_raw) >= 1 else 1
    cpu_brand = _run_cmd(["sysctl", "-n", "machdep.cpu.brand_string"]).strip()

    user_pct = sys_pct = idle_pct = 0.0
    usage_pct = 0.0
    top_out = _run_cmd(["top", "-l", "1", "-n", "0"])
    m_cpu = re.search(
        r"CPU usage:\s*([0-9.]+)%\s*user,\s*([0-9.]+)%\s*sys,\s*([0-9.]+)%\s*idle", top_out
    )
    if m_cpu:
        user_pct = float(m_cpu.group(1))
        sys_pct = float(m_cpu.group(2))
        idle_pct = float(m_cpu.group(3))
        usage_pct = round(_clamp(user_pct + sys_pct, 0.0, 100.0), 2)

    cpu_obj: Dict[str, Any] = {
        "coreCount": core_count,
        "usagePercent": usage_pct,
        "userPercent": round(_clamp(user_pct, 0.0, 100.0), 2),
        "systemPercent": round(_clamp(sys_pct, 0.0, 100.0), 2),
        "idlePercent": round(_clamp(idle_pct, 0.0, 100.0), 2),
    }
    if cpu_brand:
        cpu_obj["model"] = cpu_brand

    # Optional macOS CPU temperature via neo_get_temp / smctemp
    if shutil.which("neo_get_temp"):
        t_raw = _run_cmd(["neo_get_temp"]).strip()
        if re.match(r"^[0-9]+$", t_raw):
            tv = float(t_raw) / 1000.0 if float(t_raw) >= 1000 else float(t_raw)
            if 0 < tv <= 1000:
                cpu_obj["temperatureCelsius"] = round(tv, 1)

    # Load
    load_obj = None
    la_raw = _run_cmd(["sysctl", "-n", "vm.loadavg"])
    m_la = re.findall(r"[0-9]+(?:\.[0-9]+)?", la_raw)
    if len(m_la) >= 3:
        load_obj = {"one": float(m_la[0]), "five": float(m_la[1]), "fifteen": float(m_la[2])}

    # Memory
    mem_tot_s = _run_cmd(["sysctl", "-n", "hw.memsize"]).strip()
    mem_tot = int(mem_tot_s) if mem_tot_s.isdigit() else 0
    vm_out = _run_cmd(["vm_stat"])
    page_size = 4096
    m_ps = re.search(r"page size of ([0-9]+) bytes", vm_out)
    if m_ps:
        page_size = int(m_ps.group(1))
    pages: Dict[str, int] = {}
    for line in vm_out.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            v = v.strip().rstrip(".")
            if v.isdigit():
                pages[k.strip()] = int(v)
    active_b = (pages.get("Pages active", 0) + pages.get("Pages wired down", 0)) * page_size
    cache_b = (pages.get("Pages inactive", 0) + pages.get("Pages speculative", 0)) * page_size
    used_b = min(mem_tot, active_b)
    cache_b = min(max(0, mem_tot - used_b), cache_b)
    avail_b = max(0, mem_tot - used_b)
    memory_obj = {
        "totalBytes": mem_tot,
        "usedBytes": used_b,
        "availableBytes": avail_b,
        "bufferBytes": 0,
        "cacheBytes": cache_b,
    }

    # Disks via df -kP
    disks: List[Dict[str, Any]] = []
    seen_devs: Set[str] = set()
    df_out = _run_cmd(["df", "-kP"])
    for line in df_out.splitlines()[1:]:
        parts = line.split(None, 5)
        if len(parts) < 6:
            continue
        dev, tot_k, used_k, avail_k, _cap, mnt = parts
        if not dev.startswith("/dev/") or dev in seen_devs:
            continue
        if not tot_k.isdigit():
            continue
        tot_b = int(tot_k) * 1024
        u_b = min(tot_b, int(used_k) * 1024)
        a_b = min(tot_b, int(avail_k) * 1024)
        seen_devs.add(dev)
        disks.append(
            {
                "name": dev,
                "mount": mnt,
                "totalBytes": tot_b,
                "usedBytes": u_b,
                "availableBytes": a_b,
                "usedPercent": round(_clamp(u_b * 100.0 / tot_b, 0.0, 100.0), 1) if tot_b > 0 else 0.0,
            }
        )

    # Network via netstat -ibn
    curr_mono = time.monotonic()
    prev_mono = float(state.get("monotonic", 0.0))
    dt = curr_mono - prev_mono if prev_mono > 0 and curr_mono > prev_mono else 0.0
    prev_net = state.get("mac_net", {})
    curr_net: Dict[str, Tuple[int, int]] = {}
    for line in _run_cmd(["netstat", "-ibn"]).splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 10 and "<Link#" in parts[2]:
            name = parts[0]
            if name in exclude_ifaces or name.startswith("lo"):
                continue
            if parts[6].isdigit() and parts[9].isdigit():
                curr_net[name] = (int(parts[6]), int(parts[9]))
    ifaces: List[Dict[str, Any]] = []
    for name, (rx_b, tx_b) in curr_net.items():
        rx_rate = tx_rate = 0
        if dt > 0 and name in prev_net:
            rx_rate = int(math.floor(max(0, rx_b - prev_net[name][0]) / dt))
            tx_rate = int(math.floor(max(0, tx_b - prev_net[name][1]) / dt))
        ifaces.append(
            {
                "name": name,
                "receivedBytes": rx_b,
                "sentBytes": tx_b,
                "receiveBytesPerSecond": rx_rate,
                "sendBytesPerSecond": tx_rate,
            }
        )
    net_obj: Dict[str, Any] = {"interfaces": ifaces}
    if ifaces:
        def_if = "en0" if any(i["name"] == "en0" for i in ifaces) else ifaces[0]["name"]
        net_obj["defaultInterface"] = def_if

    payload: Dict[str, Any] = {
        "version": 1,
        "timestamp": sample_ts,
        "hostname": custom_hostname or socket.gethostname() or "mac-host",
        "os": os_str,
        "uptimeSeconds": uptime_sec,
        "cpu": cpu_obj,
        "memory": memory_obj,
        "disks": disks,
        "network": net_obj,
    }
    if load_obj:
        payload["load"] = load_obj
    new_state = {
        "timestamp": sample_ts,
        "monotonic": curr_mono,
        "mac_net": {k: list(v) for k, v in curr_net.items()},
    }
    return payload, new_state


def _atomic_write(target: Path, data: bytes) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=f".{target.name}.tmp.", dir=str(target.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, target)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="NeoServer Custom Metrics Python3 collector (JSON v1)."
    )
    parser.add_argument("-o", "--output", default="-", help="Output file path (atomic) or '-' for stdout.")
    parser.add_argument(
        "-s",
        "--state-dir",
        default=os.environ.get("NEOSERVER_STATE_DIR", "/tmp/neoserver-metrics-state"),
        help="Directory for delta snapshot state.",
    )
    parser.add_argument(
        "-d",
        "--delay",
        type=float,
        default=float(os.environ.get("NEOSERVER_FIRST_SAMPLE_DELAY", "0.35")),
        help="Initial sampling window in seconds on cold start (default: 0.35).",
    )
    parser.add_argument("--hostname", default=os.environ.get("NEOSERVER_HOSTNAME") or None)
    parser.add_argument("--os", dest="os_name", default=os.environ.get("NEOSERVER_OS") or None)
    parser.add_argument("--exclude-fstypes", default=None, help="Space-separated fs types to skip.")
    parser.add_argument("--exclude-ifaces", default=os.environ.get("NEOSERVER_EXCLUDE_IFACES", "lo"))
    parser.add_argument("--no-protocols", action="store_true")
    parser.add_argument("--no-disk-io", action="store_true")
    parser.add_argument("--no-gpus", action="store_true")
    parser.add_argument(
        "--validate",
        action="store_true",
        help="Validate payload with validate_metrics.py (if available) before publishing.",
    )
    args = parser.parse_args(argv)

    state_path = Path(args.state_dir) / "python_state.json"
    state = _load_state(state_path)
    excl_fs = (
        set(args.exclude_fstypes.split())
        if args.exclude_fstypes is not None
        else set(DEFAULT_EXCLUDE_FSTYPES)
    )
    excl_if = set(args.exclude_ifaces.split())

    sys_name = platform.system()
    if sys_name == "Linux":
        payload, new_state = _collect_linux(
            state=state,
            first_delay=max(0.0, args.delay),
            exclude_fstypes=excl_fs,
            exclude_ifaces=excl_if,
            include_protocols=not args.no_protocols,
            include_disk_io=not args.no_disk_io,
            include_gpus=not args.no_gpus,
            custom_hostname=args.hostname,
            custom_os=args.os_name,
        )
    elif sys_name == "Darwin":
        payload, new_state = _collect_macos(
            state=state,
            exclude_ifaces=excl_if,
            custom_hostname=args.hostname,
            custom_os=args.os_name,
        )
    else:
        print(f"Unsupported OS for collect_python.py: {sys_name}", file=sys.stderr)
        return 1

    raw = (json.dumps(payload, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")
    if len(raw) > MAX_PAYLOAD_BYTES:
        print(f"Payload size {len(raw)} exceeds 2 MiB NeoServer limit.", file=sys.stderr)
        return 1

    if args.validate:
        validator_dir = Path(__file__).resolve().parent.parent / "validator"
        if (validator_dir / "validate_metrics.py").is_file():
            sys.path.insert(0, str(validator_dir))
            import validate_metrics  # type: ignore

            ok, errs, _warns = validate_metrics.validate_bytes(
                raw, prev_timestamp=state.get("timestamp")
            )
            if not ok:
                for e in errs:
                    print(f"Validation failed: {e}", file=sys.stderr)
                return 1

    _save_state(state_path, new_state)

    if args.output == "-":
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
    else:
        _atomic_write(Path(args.output), raw)
    return 0


if __name__ == "__main__":
    sys.exit(main())
