#!/usr/bin/env python3
"""Exercise the capture CLI and both durable latest-success indexes."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CAPTURE = Path(__file__).with_name("self-hosting-proof-capture.py")
FLOW = "native-rebuild-test"
START = "FUNC_TESTS_START\n"
PASS = "FUNC_TEST:guest-boot:PASS\n"
COMPLETE = "FUNC_TESTS_COMPLETE\n"


class CaptureTest(unittest.TestCase):
    def test_only_completed_passing_runs_replace_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def capture(name, serial, exit_code=0, command="runner"):
                run = root / "captures" / name
                subprocess.run(
                    [sys.executable, CAPTURE, "init", "--flow", FLOW,
                     "--repo-root", root, "--run-dir", run, "--command", command],
                    check=True, capture_output=True,
                )
                if serial is not None:
                    (run / "serial.log").write_text(serial, encoding="utf-8")
                subprocess.run(
                    [sys.executable, CAPTURE, "finalize", "--run-dir", run,
                     "--exit-code", str(exit_code)],
                    check=True, capture_output=True,
                )
                return json.loads((run / "summary.json").read_text(encoding="utf-8"))

            index = root / "docs" / "self-hosting" / "latest-success"
            self.assertEqual(capture("pass", START + PASS + COMPLETE)["verdict"], "pass")
            json_index, md_index = index.with_suffix(".json"), index.with_suffix(".md")
            before = (json_index.read_bytes(), md_index.read_bytes())
            self.assertEqual(json.loads(before[0])["flows"][FLOW]["test_counts"]["pass"], 1)
            self.assertIn(b"1/1 pass", before[1])

            for name, serial, code, command, verdict in [
                ("help", None, 0, "runner --help", "incomplete"),
                ("partial", START + PASS, 0, "runner", "incomplete"),
                ("no-start", PASS + COMPLETE, 0, "runner", "incomplete"),
                ("skip", START + "FUNC_TEST:guest-boot:SKIP\n" + COMPLETE, 0, "runner", "incomplete"),
                ("marker-chatter", "log: " + START + PASS + "expected " + COMPLETE, 0, "runner", "incomplete"),
                ("late-pass", START + COMPLETE + PASS, 0, "runner", "incomplete"),
                ("early-pass", PASS + START + COMPLETE, 0, "runner", "incomplete"),
                ("reversed", COMPLETE + START + PASS, 0, "runner", "incomplete"),
                ("crossed-markers", START + PASS + "NET_TESTS_COMPLETE\n", 0, "runner", "incomplete"),
                ("crossed-result", START + "NET_TEST:network:PASS\n" + COMPLETE, 0, "runner", "incomplete"),
                ("bad-status", START + "FUNC_TEST:checked:PASSED\n" + COMPLETE, 0, "runner", "incomplete"),
                ("guest-failure", START + "FUNC_TEST:guest-boot:FAIL\n" + COMPLETE, 0, "runner", "fail"),
                ("host-failure", START + PASS + COMPLETE, 1, "runner", "fail"),
                ("late-failure", START + PASS + COMPLETE + "NET_TEST:late:FAIL:missing\n", 0, "runner", "fail"),
            ]:
                with self.subTest(name=name):
                    self.assertEqual(capture(name, serial, code, command)["verdict"], verdict)
                    self.assertEqual((json_index.read_bytes(), md_index.read_bytes()), before)

            for name, serial in [
                ("network", "NET_TESTS_START\nNET_TEST:network:PASS:ready\nNET_TESTS_COMPLETE\n"),
                ("cold-boots", START + PASS + START + START + COMPLETE),
            ]:
                with self.subTest(name=name):
                    summary = capture(name, serial.replace("\n", "\r\n"))
                    self.assertEqual(summary["verdict"], "pass")
                    capture_dir = root / "captures" / name
                    entry = json.loads(json_index.read_text(encoding="utf-8"))["flows"][FLOW]
                    self.assertEqual(Path(entry["capture_dir"]), capture_dir)
                    self.assertIn(f"`{capture_dir}`", md_index.read_text(encoding="utf-8"))

            optional = capture("optional", START + PASS + "FUNC_TEST:optional:SKIP:no hardware\n" + COMPLETE)
            self.assertEqual(optional["verdict"], "pass")
            self.assertEqual(optional["test_counts"]["skip"], 1)


if __name__ == "__main__":
    unittest.main()
