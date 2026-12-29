import pwd
import os
import contextlib
import io
import ipaddress
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from deploy import host_check as check


class HostCheckTest(unittest.TestCase):
    def test_external_epmd_fails_closed_for_both_families(self):
        for addr in ("0.0.0.0", "::", "192.0.2.1", "2001:db8::1", "127.0.0.1", "::1"):
            ip = ipaddress.ip_address(addr)
            with patch.object(check, "listeners", return_value=[(ip, 4369, "42")]):
                self.assertEqual(bool(list(check.network())), not ip.is_loopback)

    def test_external_beam_listener(self):
        with patch.object(check.Path, "iterdir", return_value=["fd"]), \
             patch.object(check.os, "readlink", return_value="socket:[11]"), \
             patch.object(check, "listeners", return_value=[
                 (ipaddress.ip_address("127.0.0.1"), 4369, "10"),
                 (ipaddress.ip_address("::"), 40400, "11")]):
            self.assertIn("External Node", next(check.network(1)))

    def test_ssh_output_redacted_and_key_file_unchanged(self):
        with tempfile.TemporaryDirectory() as tmp:
            keys = Path(tmp) / "authorized_keys"
            keys.write_text("fixture-secret")
            before = keys.stat()
            with patch.object(check.subprocess, "run") as run, \
                 contextlib.redirect_stderr(io.StringIO()) as stderr:
                run.return_value.returncode = 0
                run.return_value.stdout = f"passwordauthentication yes\nauthorizedkeysfile {keys}\nsecret fixture-secret"
                errors = list(check.ssh(f"user={pwd.getpwuid(os.getuid()).pw_name},addr=::1,host=test", keys, "SHA256:missing"))
            self.assertIn("Unsafe SSH setting: passwordauthentication", errors)
            self.assertIn("Expected SSH key missing", errors)
            self.assertNotIn("fixture-secret", str(errors) + stderr.getvalue())
            self.assertEqual(keys.stat().st_mtime_ns, before.st_mtime_ns)
            self.assertEqual(keys.read_text(), "fixture-secret")
