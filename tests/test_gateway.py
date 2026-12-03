#!/usr/bin/env python3
"""End-to-end tests for gateway router rendering and HTTP Push server."""

import http.client
import json
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "gateway"))
import gateway_push_server  # type: ignore


SAMPLE_PAYLOAD = {
    "version": 1,
    "timestamp": 1792022400,
    "hostname": "win-workstation",
    "os": "Windows 11 Pro",
    "uptimeSeconds": 7200,
    "cpu": {"coreCount": 4, "usagePercent": 22.5},
    "memory": {"totalBytes": 17179869184, "usedBytes": 8589934592},
    "disks": [],
    "network": {"interfaces": []},
}


class TestGateway(unittest.TestCase):
    def test_router_special_chars_and_anti_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            cache_dir = tdir / "targets"
            cache_dir.mkdir()
            targets_tsv = tdir / "targets.tsv"
            router_bin = tdir / "neoserver_metrics"

            # Include spaces, single quotes, shell variables, globs, and CJK characters
            name_tricky = "Office 'Main' Router $1 *"
            name_cjk = "家用 NAS 主机"
            targets_tsv.write_text(
                f"# comment\n"
                f"{name_tricky}\toffice-router\thttp_push\t-\tnotes\n"
                f"{name_cjk}\thome-nas\tssh_pull\troot@10.0.0.2\tnotes\n",
                encoding="utf-8",
            )
            (cache_dir / "office-router.json").write_text('{"router":true}\n', encoding="utf-8")

            res = subprocess.run(
                [
                    "dash",
                    str(ROOT / "gateway" / "render_router.sh"),
                    "--targets",
                    str(targets_tsv),
                    "--cache-dir",
                    str(cache_dir),
                    "--output",
                    str(router_bin),
                ],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr.decode("utf-8", "replace"))

            # Exact tricky name succeeds with pure stdout & silent stderr
            r_ok = subprocess.run([str(router_bin), name_tricky], capture_output=True, check=False)
            self.assertEqual(r_ok.returncode, 0)
            self.assertEqual(r_ok.stdout, b'{"router":true}\n')
            self.assertEqual(r_ok.stderr, b"")

            # Known target with missing cache returns exit 3
            r_miss = subprocess.run([str(router_bin), name_cjk], capture_output=True, check=False)
            self.assertEqual(r_miss.returncode, 3)
            self.assertEqual(r_miss.stdout, b"")

            # Unknown target MUST exit 2 and emit zero stdout (never fall back!)
            r_unk = subprocess.run(
                [str(router_bin), "Office 'Main' Router $1 other"],
                capture_output=True,
                check=False,
            )
            self.assertEqual(r_unk.returncode, 2)
            self.assertEqual(r_unk.stdout, b"")
            self.assertIn(b"Unknown metrics target", r_unk.stderr)

            # Duplicate Server Name rejected at render time
            targets_dup = tdir / "dup.tsv"
            targets_dup.write_text(
                "Same Name\tslug1\thttp_push\t-\tn\nSame Name\tslug2\thttp_push\t-\tn\n",
                encoding="utf-8",
            )
            r_dup = subprocess.run(
                [
                    "dash",
                    str(ROOT / "gateway" / "render_router.sh"),
                    "--targets",
                    str(targets_dup),
                    "--cache-dir",
                    str(cache_dir),
                    "--output",
                    str(tdir / "dup_router"),
                ],
                capture_output=True,
                check=False,
            )
            self.assertNotEqual(r_dup.returncode, 0)

    def test_http_push_server_auth_validation_and_atomic_publish(self):
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            cache_dir = tdir / "targets"
            tokens_file = tdir / "tokens.tsv"
            targets_file = tdir / "targets.tsv"
            tokens_file.write_text("win-pc\tsecret_tok_123\n", encoding="utf-8")
            targets_file.write_text("Windows PC\twin-pc\thttp_push\t-\tn\n", encoding="utf-8")

            srv = gateway_push_server.create_server(
                host="127.0.0.1",
                port=0,
                cache_dir=cache_dir,
                tokens_file=tokens_file,
                targets_file=targets_file,
            )
            port = srv.server_address[1]
            thread = threading.Thread(target=srv.serve_forever, daemon=True)
            thread.start()
            base = f"http://127.0.0.1:{port}"

            try:
                # 1. Unauthorized -> 401
                req_bad = urllib.request.Request(
                    f"{base}/api/v1/metrics/win-pc",
                    data=json.dumps(SAMPLE_PAYLOAD).encode("utf-8"),
                    headers={"Authorization": "Bearer wrong", "Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req_bad)
                self.assertEqual(ctx.exception.code, 401)
                ctx.exception.close()

                # 2. Valid push -> 200 & atomic file written
                req_ok = urllib.request.Request(
                    f"{base}/api/v1/metrics/win-pc",
                    data=json.dumps(SAMPLE_PAYLOAD).encode("utf-8"),
                    headers={"Authorization": "Bearer secret_tok_123", "Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req_ok) as resp:
                    self.assertEqual(resp.status, 200)
                cached = json.loads((cache_dir / "win-pc.json").read_text(encoding="utf-8"))
                self.assertEqual(cached["hostname"], "win-workstation")

                # 3. Invalid schema -> 422 and healthy cache remains intact!
                bad_doc = dict(SAMPLE_PAYLOAD)
                bad_doc["memory"] = {"totalBytes": 100, "usedBytes": 999}
                req_422 = urllib.request.Request(
                    f"{base}/api/v1/metrics/win-pc",
                    data=json.dumps(bad_doc).encode("utf-8"),
                    headers={"Authorization": "Bearer secret_tok_123", "Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx422:
                    urllib.request.urlopen(req_422)
                self.assertEqual(ctx422.exception.code, 422)
                ctx422.exception.close()
                still_ok = json.loads((cache_dir / "win-pc.json").read_text(encoding="utf-8"))
                self.assertEqual(still_ok["memory"]["totalBytes"], 17179869184)

                # 4. Over 2 MiB -> 413 early rejection before reading body
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    conn.putrequest("POST", "/api/v1/metrics/win-pc")
                    conn.putheader("Authorization", "Bearer secret_tok_123")
                    conn.putheader("Content-Type", "application/json")
                    conn.putheader("Content-Length", str(2 * 1024 * 1024 + 10))
                    conn.endheaders()
                    resp_413 = conn.getresponse()
                    self.assertEqual(resp_413.status, 413)
                    resp_413.read()
                finally:
                    conn.close()

                # 5. /healthz returns target metadata
                with urllib.request.urlopen(f"{base}/healthz") as hresp:
                    self.assertEqual(hresp.status, 200)
                    hdata = json.loads(hresp.read().decode("utf-8"))
                    self.assertIn("win-pc", hdata["targets"])
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
