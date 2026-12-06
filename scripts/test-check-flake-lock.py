#!/usr/bin/env python3

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).with_name("check-flake-lock.py")


class FlakeLockTests(unittest.TestCase):
    def check(self, nodes):
        with tempfile.TemporaryDirectory() as temp:
            lockfile = Path(temp) / "flake.lock"
            lockfile.write_text(json.dumps({"nodes": nodes}), encoding="utf-8")
            return subprocess.run(
                [sys.executable, CHECK, lockfile], check=False, capture_output=True, text=True,
            )

    def test_remote_locks_and_follows_remain_valid(self):
        result = self.check({
            "root": {"inputs": {"nixpkgs": "external"}},
            "external": {
                "inputs": {"follows": ["nixpkgs"]},
                "original": {"type": "github", "owner": "NixOS", "repo": "nixpkgs"},
                "locked": {"type": "git", "url": "ssh://git@example.org/project"},
            },
        })
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_local_references_in_either_field(self):
        for field, source in [
            ("original", {"type": "path", "path": "../other"}),
            ("locked", {"type": "path", "path": "/nix/store/abc"}),
            ("original", {"type": "git", "url": "git+file:///tmp/project"}),
            ("locked", {"type": "tarball", "url": "file:///tmp/source.tar.gz"}),
            ("locked", {"type": "git", "url": "../project"}),
        ]:
            with self.subTest(field=field, source=source):
                result = self.check({"nested": {field: source}})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"nested.{field}: local input", result.stderr)


if __name__ == "__main__":
    unittest.main()
