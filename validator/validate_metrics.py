#!/usr/bin/env python3
"""Strict NeoServer Custom Metrics JSON v1 validator.

Implements every documented rule from:
https://www.makerneo.com/en/manual/neoserver/custom-metrics.html
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from typing import Any, Dict, List, Optional, Tuple

MAX_PAYLOAD_BYTES = 2 * 1024 * 1024  # 2 MiB
MAX_NUMBER = 9_000_000_000_000_000
MAX_UPTIME_SECONDS = 1_000_000_000_000
MAX_TEMPERATURE_C = 1000
MAX_CORE_COUNT = 65536
MAX_STRING_UTF8_BYTES = 4096
MAX_ARRAY_LEN = 256

CPU_BREAKDOWN_FIELDS = (
    "userPercent",
    "systemPercent",
    "nicePercent",
    "idlePercent",
    "iowaitPercent",
    "irqPercent",
    "softirqPercent",
    "stealPercent",
    "guestPercent",
    "guestNicePercent",
)

DISK_IO_FIELDS = (
    "readBytesPerSecond",
    "writeBytesPerSecond",
    "readBytes",
    "writeBytes",
    "readIOPS",
    "writeIOPS",
    "readWaitMilliseconds",
    "writeWaitMilliseconds",
)

NET_OPTIONAL_COUNTERS = (
    "rxPackets",
    "rxErrors",
    "rxDrops",
    "rxFifo",
    "rxFrame",
    "rxCompressed",
    "rxMulticast",
    "txPackets",
    "txErrors",
    "txDrops",
    "txFifo",
    "txColls",
    "txCarrier",
    "txCompressed",
)

PROTOCOL_FIELDS: Dict[str, Tuple[str, ...]] = {
    "ip": (
        "forwarding",
        "defaultTTL",
        "inReceives",
        "inHdrErrors",
        "inAddrErrors",
        "forwDatagrams",
        "inUnknownProtos",
        "inDiscards",
        "inDelivers",
        "outRequests",
        "outDiscards",
        "outNoRoutes",
        "reasmTimeout",
        "reasmReqds",
        "reasmOKs",
        "reasmFails",
        "fragOKs",
        "fragFails",
        "fragCreates",
    ),
    "icmp": (
        "inMsgs",
        "inErrors",
        "inCsumErrors",
        "inDestUnreachs",
        "inTimeExcds",
        "inParmProbs",
        "inSrcQuenchs",
        "inRedirects",
        "inEchos",
        "inEchoReps",
        "inTimestamps",
        "inTimestampReps",
        "inAddrMasks",
        "inAddrMaskReps",
        "outMsgs",
        "outErrors",
        "outCsumErrors",
        "outDestUnreachs",
        "outTimeExcds",
        "outParmProbs",
        "outSrcQuenchs",
        "outRedirects",
        "outEchos",
        "outEchoReps",
        "outTimestamps",
        "outTimestampReps",
        "outAddrMasks",
        "outAddrMaskReps",
    ),
    "tcp": (
        "rtoAlgorithm",
        "rtoMin",
        "rtoMax",
        "maxConn",
        "activeOpens",
        "passiveOpens",
        "attemptFails",
        "estabResets",
        "currEstab",
        "inSegs",
        "outSegs",
        "retransSegs",
        "inErrs",
        "outRsts",
    ),
    "udp": (
        "inDatagrams",
        "noPorts",
        "inErrors",
        "outDatagrams",
        "rcvbufErrors",
        "sndbufErrors",
        "inCsumErrors",
        "ignoredMulti",
    ),
}

GPU_TEXT_FIELDS = (
    "productBrand",
    "productArchitecture",
    "serial",
    "uuid",
    "minorNumber",
    "vbiosVersion",
    "multigpuBoard",
    "boardId",
    "gpuPartNumber",
    "gpuModuleId",
    "performanceState",
)

GPU_PERCENT_FIELDS = (
    "usagePercent",
    "encoderPercent",
    "decoderPercent",
    "fanPercent",
)


def _is_number(val: Any) -> bool:
    return isinstance(val, (int, float)) and not isinstance(val, bool)


def _is_int(val: Any) -> bool:
    if isinstance(val, bool):
        return False
    if isinstance(val, int):
        return True
    if isinstance(val, float) and math.isfinite(val) and val.is_integer():
        return True
    return False


class MetricsValidator:
    """Validates a NeoServer custom metrics v1 JSON payload."""

    def __init__(self, prev_timestamp: Optional[float] = None) -> None:
        self.errors: List[str] = []
        self.warnings: List[str] = []
        self.prev_timestamp = prev_timestamp

    def err(self, path: str, msg: str) -> None:
        self.errors.append(f"{path}: {msg}")

    def warn(self, path: str, msg: str) -> None:
        self.warnings.append(f"{path}: {msg}")

    def _check_global_limits(self, obj: Any, path: str = "metrics") -> None:
        if isinstance(obj, str):
            utf8_len = len(obj.encode("utf-8"))
            if utf8_len > MAX_STRING_UTF8_BYTES:
                self.err(path, f"UTF-8 byte length {utf8_len} exceeds {MAX_STRING_UTF8_BYTES}")
        elif isinstance(obj, list):
            if len(obj) > MAX_ARRAY_LEN:
                self.err(path, f"array length {len(obj)} exceeds {MAX_ARRAY_LEN}")
            for idx, item in enumerate(obj):
                self._check_global_limits(item, f"{path}[{idx}]")
        elif isinstance(obj, dict):
            for k, v in obj.items():
                if len(k.encode("utf-8")) > MAX_STRING_UTF8_BYTES:
                    self.err(f"{path}.{k}", f"key UTF-8 length exceeds {MAX_STRING_UTF8_BYTES}")
                self._check_global_limits(v, f"{path}.{k}")
        elif _is_number(obj):
            if not math.isfinite(obj):
                self.err(path, "must be a finite JSON number (NaN/Infinity rejected)")

    def _check_number(
        self,
        val: Any,
        path: str,
        *,
        min_val: float = 0,
        max_val: float = MAX_NUMBER,
        strictly_positive: bool = False,
        integer_only: bool = False,
    ) -> Optional[float]:
        if not _is_number(val):
            self.err(path, f"must be a JSON number, got {type(val).__name__}")
            return None
        if not math.isfinite(val):
            self.err(path, "must be finite (NaN/Infinity rejected)")
            return None
        if integer_only and not _is_int(val):
            self.err(path, f"must be an integer, got {val!r}")
            return None
        if strictly_positive:
            if val <= min_val:
                self.err(path, f"is out of range (must be > {min_val}, got {val})")
                return None
        elif val < min_val:
            self.err(path, f"is out of range (must be >= {min_val}, got {val})")
            return None
        if val > max_val:
            self.err(path, f"is out of range (must be <= {max_val}, got {val})")
            return None
        return float(val)

    def _check_string(self, val: Any, path: str, *, non_empty: bool = False) -> Optional[str]:
        if not isinstance(val, str):
            self.err(path, f"must be a string, got {type(val).__name__}")
            return None
        if non_empty and not val.strip():
            self.err(path, "must not be empty")
            return None
        return val

    def _validate_cpu(self, cpu: Any) -> None:
        if not isinstance(cpu, dict):
            self.err("metrics.cpu", "is required and must be an object")
            return

        if "usagePercent" not in cpu or cpu["usagePercent"] is None:
            self.err("metrics.cpu.usagePercent", "is required")
        else:
            self._check_number(cpu["usagePercent"], "metrics.cpu.usagePercent", min_val=0, max_val=100)

        core_count: Optional[int] = None
        if "coreCount" not in cpu or cpu["coreCount"] is None:
            self.err("metrics.cpu.coreCount", "is required")
        else:
            cc = self._check_number(
                cpu["coreCount"],
                "metrics.cpu.coreCount",
                min_val=1,
                max_val=MAX_CORE_COUNT,
                integer_only=True,
            )
            if cc is not None:
                core_count = int(cc)

        if "model" in cpu and cpu["model"] is not None:
            self._check_string(cpu["model"], "metrics.cpu.model")

        if "temperatureCelsius" in cpu and cpu["temperatureCelsius"] is not None:
            temp = self._check_number(
                cpu["temperatureCelsius"],
                "metrics.cpu.temperatureCelsius",
                min_val=0,
                max_val=MAX_TEMPERATURE_C,
            )
            if temp == 0:
                self.warn(
                    "metrics.cpu.temperatureCelsius",
                    "value is 0 (hidden by NeoServer; omit field when sensor is unavailable)",
                )

        for field in CPU_BREAKDOWN_FIELDS:
            if field in cpu and cpu[field] is not None:
                self._check_number(cpu[field], f"metrics.cpu.{field}", min_val=0, max_val=100)

        if "cores" in cpu and cpu["cores"] is not None:
            cores = cpu["cores"]
            if not isinstance(cores, list):
                self.err("metrics.cpu.cores", "must be an array")
            else:
                if core_count is not None and len(cores) != core_count:
                    self.err(
                        "metrics.cpu.cores",
                        f"length {len(cores)} must equal cpu.coreCount ({core_count})",
                    )
                for idx, item in enumerate(cores):
                    cpath = f"metrics.cpu.cores[{idx}]"
                    if not isinstance(item, dict):
                        self.err(cpath, "must be an object")
                        continue
                    if "usagePercent" not in item or item["usagePercent"] is None:
                        self.err(f"{cpath}.usagePercent", "is required")
                    else:
                        self._check_number(
                            item["usagePercent"], f"{cpath}.usagePercent", min_val=0, max_val=100
                        )
                    for field in CPU_BREAKDOWN_FIELDS:
                        if field in item and item[field] is not None:
                            self._check_number(
                                item[field], f"{cpath}.{field}", min_val=0, max_val=100
                            )

    def _validate_load(self, load: Any) -> None:
        if not isinstance(load, dict):
            self.err("metrics.load", "must be an object")
            return
        for field in ("one", "five", "fifteen"):
            if field in load and load[field] is not None:
                self._check_number(load[field], f"metrics.load.{field}")

    def _validate_memory(self, mem: Any) -> None:
        if not isinstance(mem, dict):
            self.err("metrics.memory", "is required and must be an object")
            return

        total = None
        used = None
        if "totalBytes" not in mem or mem["totalBytes"] is None:
            self.err("metrics.memory.totalBytes", "is required")
        else:
            total = self._check_number(mem["totalBytes"], "metrics.memory.totalBytes")

        if "usedBytes" not in mem or mem["usedBytes"] is None:
            self.err("metrics.memory.usedBytes", "is required")
        else:
            used = self._check_number(mem["usedBytes"], "metrics.memory.usedBytes")

        buf = 0.0
        if "bufferBytes" in mem and mem["bufferBytes"] is not None:
            b = self._check_number(mem["bufferBytes"], "metrics.memory.bufferBytes")
            if b is not None:
                buf = b

        cache = 0.0
        if "cacheBytes" in mem and mem["cacheBytes"] is not None:
            c = self._check_number(mem["cacheBytes"], "metrics.memory.cacheBytes")
            if c is not None:
                cache = c

        avail = None
        if "availableBytes" in mem and mem["availableBytes"] is not None:
            avail = self._check_number(mem["availableBytes"], "metrics.memory.availableBytes")

        if total is not None and used is not None:
            if used + buf + cache > total:
                self.err(
                    "metrics.memory",
                    f"usedBytes ({used}) + bufferBytes ({buf}) + cacheBytes ({cache}) "
                    f"exceeds totalBytes ({total})",
                )
        if total is not None and avail is not None and avail > total:
            self.err(
                "metrics.memory.availableBytes",
                f"exceeds totalBytes ({avail} > {total})",
            )

    def _validate_swap(self, swap: Any) -> None:
        if not isinstance(swap, dict):
            self.err("metrics.swap", "must be an object")
            return
        total = 0.0
        used = 0.0
        if "totalBytes" in swap and swap["totalBytes"] is not None:
            t = self._check_number(swap["totalBytes"], "metrics.swap.totalBytes")
            if t is not None:
                total = t
        if "usedBytes" in swap and swap["usedBytes"] is not None:
            u = self._check_number(swap["usedBytes"], "metrics.swap.usedBytes")
            if u is not None:
                used = u
        if used > total:
            self.err("metrics.swap.usedBytes", f"exceeds totalBytes ({used} > {total})")

    def _validate_disks(self, disks: Any) -> None:
        if not isinstance(disks, list):
            self.err("metrics.disks", "is required and must be an array")
            return

        seen_names = set()
        for idx, disk in enumerate(disks):
            dpath = f"metrics.disks[{idx}]"
            if not isinstance(disk, dict):
                self.err(dpath, "must be an object")
                continue

            if "name" not in disk or disk["name"] is None:
                self.err(f"{dpath}.name", "is required")
            else:
                name = self._check_string(disk["name"], f"{dpath}.name", non_empty=True)
                if name is not None:
                    if name in seen_names:
                        self.err(f"{dpath}.name", f"duplicate disk name {name!r} rejects whole sample")
                    seen_names.add(name)

            if "mount" not in disk or disk["mount"] is None:
                self.err(f"{dpath}.mount", "is required")
            else:
                self._check_string(disk["mount"], f"{dpath}.mount", non_empty=True)

            total = used = avail = None
            for req in ("totalBytes", "usedBytes", "availableBytes"):
                if req not in disk or disk[req] is None:
                    self.err(f"{dpath}.{req}", "is required")
                else:
                    val = self._check_number(disk[req], f"{dpath}.{req}")
                    if req == "totalBytes":
                        total = val
                    elif req == "usedBytes":
                        used = val
                    elif req == "availableBytes":
                        avail = val

            if total is not None:
                if used is not None and used > total:
                    self.err(f"{dpath}.usedBytes", f"is out of range ({used} > totalBytes {total})")
                if avail is not None and avail > total:
                    self.err(
                        f"{dpath}.availableBytes",
                        f"is out of range ({avail} > totalBytes {total})",
                    )

            if "type" in disk and disk["type"] is not None:
                self._check_string(disk["type"], f"{dpath}.type")

            if "usedPercent" in disk and disk["usedPercent"] is not None:
                self._check_number(disk["usedPercent"], f"{dpath}.usedPercent", min_val=0, max_val=100)

            if "inodes" in disk and disk["inodes"] is not None:
                inodes = disk["inodes"]
                if not isinstance(inodes, dict):
                    self.err(f"{dpath}.inodes", "must be an object")
                else:
                    itotal = self._check_number(inodes.get("total", 0), f"{dpath}.inodes.total")
                    iused = self._check_number(inodes.get("used", 0), f"{dpath}.inodes.used")
                    if itotal is not None and iused is not None and iused > itotal:
                        self.err(
                            f"{dpath}.inodes.used",
                            f"exceeds inodes.total ({iused} > {itotal})",
                        )

            if "io" in disk and disk["io"] is not None:
                io = disk["io"]
                if not isinstance(io, dict):
                    self.err(f"{dpath}.io", "must be an object")
                else:
                    for field in DISK_IO_FIELDS:
                        if field in io and io[field] is not None:
                            self._check_number(io[field], f"{dpath}.io.{field}")

    def _validate_network(self, network: Any) -> None:
        if not isinstance(network, dict):
            self.err("metrics.network", "is required and must be an object")
            return

        if "interfaces" not in network or network["interfaces"] is None:
            self.err("metrics.network.interfaces", "is required")
            return

        interfaces = network["interfaces"]
        if not isinstance(interfaces, list):
            self.err("metrics.network.interfaces", "must be an array")
            return

        seen_names = set()
        for idx, iface in enumerate(interfaces):
            ipath = f"metrics.network.interfaces[{idx}]"
            if not isinstance(iface, dict):
                self.err(ipath, "must be an object")
                continue

            if "name" not in iface or iface["name"] is None:
                self.err(f"{ipath}.name", "is required")
            else:
                name = self._check_string(iface["name"], f"{ipath}.name", non_empty=True)
                if name is not None:
                    if name in seen_names:
                        self.err(f"{ipath}.name", f"duplicate interface name {name!r}")
                    seen_names.add(name)

            for req in (
                "receivedBytes",
                "sentBytes",
                "receiveBytesPerSecond",
                "sendBytesPerSecond",
            ):
                if req not in iface or iface[req] is None:
                    self.err(f"{ipath}.{req}", "is required")
                else:
                    self._check_number(iface[req], f"{ipath}.{req}")

            for opt in NET_OPTIONAL_COUNTERS:
                if opt in iface and iface[opt] is not None:
                    self._check_number(iface[opt], f"{ipath}.{opt}")

        if len(interfaces) > 0:
            if "defaultInterface" not in network or network["defaultInterface"] is None:
                self.err(
                    "metrics.network.defaultInterface",
                    "is required when network.interfaces is non-empty",
                )
            else:
                default_iface = self._check_string(
                    network["defaultInterface"],
                    "metrics.network.defaultInterface",
                    non_empty=True,
                )
                if default_iface is not None and default_iface not in seen_names:
                    self.err(
                        "metrics.network.defaultInterface",
                        f"{default_iface!r} must match an interface in network.interfaces",
                    )
        elif "defaultInterface" in network and network["defaultInterface"] is not None:
            self._check_string(network["defaultInterface"], "metrics.network.defaultInterface")

    def _validate_protocols(self, protocols: Any) -> None:
        if not isinstance(protocols, dict):
            self.err("metrics.protocols", "must be an object")
            return

        for proto, fields in PROTOCOL_FIELDS.items():
            if proto not in protocols or protocols[proto] is None:
                continue
            section = protocols[proto]
            ppath = f"metrics.protocols.{proto}"
            if not isinstance(section, dict):
                self.err(ppath, "must be an object")
                continue
            for field in fields:
                if field in section and section[field] is not None:
                    min_val = -1 if (proto == "tcp" and field == "maxConn") else 0
                    self._check_number(section[field], f"{ppath}.{field}", min_val=min_val)

    def _validate_gpus(self, gpus: Any) -> None:
        if not isinstance(gpus, list):
            self.err("metrics.gpus", "must be an array")
            return

        seen_ids = set()
        for idx, gpu in enumerate(gpus):
            gpath = f"metrics.gpus[{idx}]"
            if not isinstance(gpu, dict):
                self.err(gpath, "must be an object")
                continue

            if "id" not in gpu or gpu["id"] is None:
                self.err(f"{gpath}.id", "is required")
            else:
                gid = gpu["id"]
                if isinstance(gid, str):
                    gid = self._check_string(gid, f"{gpath}.id", non_empty=True)
                elif _is_int(gid) and gid >= 0:
                    gid = str(int(gid))
                else:
                    self.err(f"{gpath}.id", "must be a non-empty string or non-negative integer")
                    gid = None
                if gid is not None:
                    if gid in seen_ids:
                        self.err(f"{gpath}.id", f"duplicate GPU id {gid!r}")
                    seen_ids.add(gid)

            if "productName" not in gpu or gpu["productName"] is None:
                self.err(f"{gpath}.productName", "is required")
            else:
                self._check_string(gpu["productName"], f"{gpath}.productName", non_empty=True)

            for field in GPU_PERCENT_FIELDS:
                if field in gpu and gpu[field] is not None:
                    self._check_number(gpu[field], f"{gpath}.{field}", min_val=0, max_val=100)

            if "temperatureCelsius" in gpu and gpu["temperatureCelsius"] is not None:
                self._check_number(
                    gpu["temperatureCelsius"],
                    f"{gpath}.temperatureCelsius",
                    min_val=0,
                    max_val=MAX_TEMPERATURE_C,
                )

            if "memory" in gpu and gpu["memory"] is not None:
                gmem = gpu["memory"]
                if not isinstance(gmem, dict):
                    self.err(f"{gpath}.memory", "must be an object")
                else:
                    total = self._check_number(gmem.get("totalBytes", 0), f"{gpath}.memory.totalBytes")
                    used = self._check_number(gmem.get("usedBytes", 0), f"{gpath}.memory.usedBytes")
                    if total is not None and used is not None and used > total:
                        self.err(
                            f"{gpath}.memory.usedBytes",
                            f"exceeds totalBytes ({used} > {total})",
                        )

            if "power" in gpu and gpu["power"] is not None:
                power = gpu["power"]
                if not isinstance(power, dict):
                    self.err(f"{gpath}.power", "must be an object")
                else:
                    if "state" in power and power["state"] is not None:
                        self._check_string(power["state"], f"{gpath}.power.state")
                    if "drawWatts" in power and power["drawWatts"] is not None:
                        self._check_number(power["drawWatts"], f"{gpath}.power.drawWatts")
                    if "limitWatts" in power and power["limitWatts"] is not None:
                        self._check_number(power["limitWatts"], f"{gpath}.power.limitWatts")

            for field in GPU_TEXT_FIELDS:
                if field in gpu and gpu[field] is not None:
                    self._check_string(gpu[field], f"{gpath}.{field}")

            if "processes" in gpu and gpu["processes"] is not None:
                procs = gpu["processes"]
                if not isinstance(procs, list):
                    self.err(f"{gpath}.processes", "must be an array")
                else:
                    for pidx, proc in enumerate(procs):
                        ppath = f"{gpath}.processes[{pidx}]"
                        if not isinstance(proc, dict):
                            self.err(ppath, "must be an object")
                            continue
                        if "pid" not in proc or proc["pid"] is None:
                            self.err(f"{ppath}.pid", "is required")
                        else:
                            self._check_number(proc["pid"], f"{ppath}.pid", integer_only=True)
                        if "name" not in proc or proc["name"] is None:
                            self.err(f"{ppath}.name", "is required")
                        else:
                            self._check_string(proc["name"], f"{ppath}.name", non_empty=True)
                        if "type" in proc and proc["type"] is not None:
                            self._check_string(proc["type"], f"{ppath}.type")
                        if "usedMemoryBytes" in proc and proc["usedMemoryBytes"] is not None:
                            self._check_number(
                                proc["usedMemoryBytes"], f"{ppath}.usedMemoryBytes"
                            )

    def validate_bytes(self, raw: bytes) -> Tuple[bool, List[str], List[str]]:
        if len(raw) == 0:
            self.err("metrics", "payload is empty")
            return False, self.errors, self.warnings

        if len(raw) > MAX_PAYLOAD_BYTES:
            self.err(
                "metrics",
                f"payload size {len(raw)} bytes exceeds 2 MiB limit ({MAX_PAYLOAD_BYTES})",
            )
            return False, self.errors, self.warnings

        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            self.err("metrics", f"invalid UTF-8: {exc}")
            return False, self.errors, self.warnings

        def _reject_constant(const: str) -> Any:
            raise ValueError(f"disallowed JSON constant: {const}")

        try:
            data = json.loads(text, parse_constant=_reject_constant)
        except Exception as exc:
            self.err("metrics", f"invalid JSON: {exc}")
            return False, self.errors, self.warnings

        return self.validate_object(data)

    def validate_object(self, data: Any) -> Tuple[bool, List[str], List[str]]:
        if not isinstance(data, dict):
            self.err("metrics", f"root must be a JSON object, got {type(data).__name__}")
            return False, self.errors, self.warnings

        self._check_global_limits(data)

        # Required top-level fields
        if "version" not in data or data["version"] is None:
            self.err("metrics.version", "is required")
        elif not _is_int(data["version"]) or int(data["version"]) != 1:
            self.err("metrics.version", f"must be 1, got {data['version']!r}")

        ts = None
        if "timestamp" not in data or data["timestamp"] is None:
            self.err("metrics.timestamp", "is required")
        else:
            ts = self._check_number(
                data["timestamp"], "metrics.timestamp", min_val=0, strictly_positive=True
            )
            if ts is not None and self.prev_timestamp is not None:
                if ts < self.prev_timestamp:
                    self.warn(
                        "metrics.timestamp",
                        f"moved backwards ({ts} < {self.prev_timestamp}); "
                        "iOS history chart may drop older samples",
                    )

        if "hostname" not in data or data["hostname"] is None:
            self.err("metrics.hostname", "is required")
        else:
            self._check_string(data["hostname"], "metrics.hostname", non_empty=True)

        if "os" not in data or data["os"] is None:
            self.err("metrics.os", "is required")
        else:
            self._check_string(data["os"], "metrics.os", non_empty=True)

        if "uptimeSeconds" not in data or data["uptimeSeconds"] is None:
            self.err("metrics.uptimeSeconds", "is required")
        else:
            self._check_number(
                data["uptimeSeconds"],
                "metrics.uptimeSeconds",
                min_val=0,
                max_val=MAX_UPTIME_SECONDS,
            )

        if "cpu" not in data or data["cpu"] is None:
            self.err("metrics.cpu", "is required")
        else:
            self._validate_cpu(data["cpu"])

        if "memory" not in data or data["memory"] is None:
            self.err("metrics.memory", "is required")
        else:
            self._validate_memory(data["memory"])

        if "disks" not in data or data["disks"] is None:
            self.err("metrics.disks", "is required")
        else:
            self._validate_disks(data["disks"])

        if "network" not in data or data["network"] is None:
            self.err("metrics.network", "is required")
        else:
            self._validate_network(data["network"])

        # Optional top-level sections
        if "load" in data and data["load"] is not None:
            self._validate_load(data["load"])
        if "swap" in data and data["swap"] is not None:
            self._validate_swap(data["swap"])
        if "protocols" in data and data["protocols"] is not None:
            self._validate_protocols(data["protocols"])
        if "gpus" in data and data["gpus"] is not None:
            self._validate_gpus(data["gpus"])

        return len(self.errors) == 0, self.errors, self.warnings


def validate_bytes(
    raw: bytes, prev_timestamp: Optional[float] = None
) -> Tuple[bool, List[str], List[str]]:
    return MetricsValidator(prev_timestamp=prev_timestamp).validate_bytes(raw)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Validate NeoServer Custom Metrics JSON v1 payload."
    )
    parser.add_argument(
        "path",
        nargs="?",
        default="-",
        help="Path to JSON file, or '-' to read from stdin (default: -).",
    )
    parser.add_argument(
        "--prev-timestamp",
        type=float,
        default=None,
        help="Optional previous sample Unix timestamp to check monotonicity.",
    )
    parser.add_argument(
        "--json",
        dest="as_json",
        action="store_true",
        help="Print structured JSON validation result.",
    )
    parser.add_argument(
        "--strict-warnings",
        action="store_true",
        help="Treat best-practice warnings as non-zero exit failures.",
    )
    args = parser.parse_args(argv)

    try:
        if args.path == "-":
            raw = sys.stdin.buffer.read()
        else:
            with open(args.path, "rb") as fh:
                raw = fh.read()
    except OSError as exc:
        if args.as_json:
            print(json.dumps({"valid": False, "errors": [str(exc)], "warnings": []}))
        else:
            print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    valid, errors, warnings = validate_bytes(raw, prev_timestamp=args.prev_timestamp)
    passed = valid and (not args.strict_warnings or len(warnings) == 0)

    if args.as_json:
        print(
            json.dumps(
                {
                    "valid": passed,
                    "bytes": len(raw),
                    "errors": errors,
                    "warnings": warnings,
                },
                ensure_ascii=False,
            )
        )
    else:
        if passed:
            print(f"OK ({len(raw)} bytes)")
            for w in warnings:
                print(f"WARN: {w}", file=sys.stderr)
        else:
            for e in errors:
                print(f"ERROR: {e}", file=sys.stderr)
            for w in warnings:
                print(f"WARN: {w}", file=sys.stderr)

    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
