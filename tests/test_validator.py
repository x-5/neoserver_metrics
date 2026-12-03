#!/usr/bin/env python3
"""Unit tests for validator/validate_metrics.py covering every NeoServer JSON v1 rule."""

import copy
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "validator"))
import validate_metrics  # type: ignore


MINIMAL_VALID = {
    "version": 1,
    "timestamp": 1792022400,
    "hostname": "nas",
    "os": "BusyBox Linux",
    "uptimeSeconds": 3600,
    "cpu": {"coreCount": 1, "usagePercent": 5},
    "memory": {"totalBytes": 268435456, "usedBytes": 67108864},
    "disks": [],
    "network": {"interfaces": []},
}

OFFICIAL_ROUTER_EXAMPLE = {
    "version": 1,
    "timestamp": 1792022400,
    "hostname": "router-office",
    "os": "ASUSWRT-Merlin 3004.388.12_2",
    "uptimeSeconds": 86461,
    "cpu": {
        "model": "Router CPU",
        "coreCount": 2,
        "usagePercent": 18.5,
        "userPercent": 12,
        "systemPercent": 6.5,
        "temperatureCelsius": 52,
        "cores": [{"usagePercent": 17}, {"usagePercent": 20}],
    },
    "load": {"one": 0.25, "five": 0.15, "fifteen": 0.1},
    "memory": {
        "totalBytes": 524288000,
        "usedBytes": 209715200,
        "availableBytes": 314572800,
        "bufferBytes": 10485760,
        "cacheBytes": 104857600,
    },
    "swap": {"totalBytes": 1073741824, "usedBytes": 1048576},
    "disks": [
        {
            "name": "/dev/sda1",
            "type": "ext4",
            "mount": "/tmp/mnt/SSD_120GB",
            "totalBytes": 117609832448,
            "usedBytes": 71489859584,
            "availableBytes": 40101621760,
            "usedPercent": 64,
            "inodes": {"total": 100000, "used": 2000},
            "io": {
                "readBytesPerSecond": 1048576,
                "writeBytesPerSecond": 524288,
                "readBytes": 1073741825,
                "writeBytes": 536870913,
                "readIOPS": 50,
                "writeIOPS": 25,
                "readWaitMilliseconds": 2,
                "writeWaitMilliseconds": 3,
            },
        }
    ],
    "network": {
        "defaultInterface": "br0",
        "interfaces": [
            {
                "name": "br0",
                "receivedBytes": 1073741824,
                "sentBytes": 536870912,
                "receiveBytesPerSecond": 102400,
                "sendBytesPerSecond": 51200,
                "rxPackets": 10000,
                "txPackets": 8000,
                "rxErrors": 1,
                "txErrors": 0,
            }
        ],
    },
    "protocols": {"tcp": {"maxConn": -1, "currEstab": 8, "inSegs": 1000, "outSegs": 800, "retransSegs": 2}},
}


def _check(obj, prev_ts=None):
    raw = json.dumps(obj).encode("utf-8")
    return validate_metrics.validate_bytes(raw, prev_timestamp=prev_ts)


class TestMetricsValidator(unittest.TestCase):
    def test_minimal_and_official_router_pass(self):
        ok, errs, warns = _check(MINIMAL_VALID)
        self.assertTrue(ok, errs)
        self.assertEqual(warns, [])

        ok, errs, warns = _check(OFFICIAL_ROUTER_EXAMPLE)
        self.assertTrue(ok, errs)
        self.assertEqual(warns, [])

    def test_unknown_extra_fields_ignored(self):
        doc = copy.deepcopy(MINIMAL_VALID)
        doc["customExtraField"] = {"note": "allowed by NeoServer"}
        ok, errs, _ = _check(doc)
        self.assertTrue(ok, errs)

    def test_tcp_max_conn_negative_one_allowed_others_rejected(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["protocols"]["tcp"]["maxConn"] = -1
        ok, errs, _ = _check(doc)
        self.assertTrue(ok, errs)

        doc["protocols"]["tcp"]["inSegs"] = -1
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("protocols.tcp.inSegs" in e for e in errs))

    def test_reject_boolean_and_nan_and_infinity(self):
        doc = copy.deepcopy(MINIMAL_VALID)
        doc["cpu"]["usagePercent"] = True
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("usagePercent" in e for e in errs))

        bad_nan = b'{"version":1,"timestamp":1,"hostname":"a","os":"b","uptimeSeconds":NaN,"cpu":{"coreCount":1,"usagePercent":1},"memory":{"totalBytes":1,"usedBytes":0},"disks":[],"network":{"interfaces":[]}}'
        ok, errs, _ = validate_metrics.validate_bytes(bad_nan)
        self.assertFalse(ok)

    def test_reject_payload_over_2mib(self):
        oversized = b" " * (2 * 1024 * 1024 + 1)
        ok, errs, _ = validate_metrics.validate_bytes(oversized)
        self.assertFalse(ok)
        self.assertTrue(any("2 MiB" in e for e in errs))

    def test_reject_string_over_4096_utf8_bytes_and_array_over_256(self):
        doc = copy.deepcopy(MINIMAL_VALID)
        doc["hostname"] = "汉" * 1400  # 4200 UTF-8 bytes > 4096
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("4096" in e for e in errs))

        doc2 = copy.deepcopy(MINIMAL_VALID)
        doc2["disks"] = [
            {"name": f"/dev/sd{i}", "mount": f"/m{i}", "totalBytes": 10, "usedBytes": 1, "availableBytes": 9}
            for i in range(257)
        ]
        ok, errs, _ = _check(doc2)
        self.assertFalse(ok)
        self.assertTrue(any("256" in e for e in errs))

    def test_cpu_cores_length_must_match_core_count(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["cpu"]["cores"] = [{"usagePercent": 10}]  # coreCount is 2
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("metrics.cpu.cores" in e for e in errs))

    def test_memory_invariant_enforced(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["memory"]["cacheBytes"] = doc["memory"]["totalBytes"]
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("metrics.memory" in e for e in errs))

    def test_duplicate_disk_name_and_out_of_range_rejected(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["disks"].append(copy.deepcopy(doc["disks"][0]))
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("duplicate disk name" in e for e in errs))

        doc2 = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc2["disks"][0]["usedBytes"] = doc2["disks"][0]["totalBytes"] + 1
        ok, errs, _ = _check(doc2)
        self.assertFalse(ok)
        self.assertTrue(any("usedBytes" in e for e in errs))

    def test_network_default_interface_membership(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["network"]["defaultInterface"] = "eth99"
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("defaultInterface" in e for e in errs))

    def test_warnings_for_zero_temp_and_backwards_timestamp(self):
        doc = copy.deepcopy(OFFICIAL_ROUTER_EXAMPLE)
        doc["cpu"]["temperatureCelsius"] = 0
        ok, errs, warns = _check(doc, prev_ts=doc["timestamp"] + 100)
        self.assertTrue(ok, errs)
        self.assertTrue(any("temperatureCelsius" in w for w in warns))
        self.assertTrue(any("moved backwards" in w for w in warns))

    def test_gpu_validation(self):
        doc = copy.deepcopy(MINIMAL_VALID)
        doc["gpus"] = [
            {
                "id": "GPU-0",
                "productName": "NVIDIA RTX 4090",
                "usagePercent": 50,
                "temperatureCelsius": 65,
                "memory": {"totalBytes": 24000, "usedBytes": 12000},
                "power": {"state": "P0", "drawWatts": 250, "limitWatts": 450},
                "processes": [{"pid": 123, "name": "python3", "usedMemoryBytes": 1000}],
            }
        ]
        ok, errs, _ = _check(doc)
        self.assertTrue(ok, errs)

        doc["gpus"].append({"id": "GPU-0", "productName": "Dup"})
        ok, errs, _ = _check(doc)
        self.assertFalse(ok)
        self.assertTrue(any("duplicate GPU id" in e for e in errs))


if __name__ == "__main__":
    unittest.main()
