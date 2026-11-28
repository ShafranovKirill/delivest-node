import importlib.util
import json
import os
import socket
import ssl
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


MODULE_PATH = Path(__file__).resolve().parents[1] / "deploy/router.py"
spec = importlib.util.spec_from_file_location("delivest_router", MODULE_PATH)
router = importlib.util.module_from_spec(spec)
spec.loader.exec_module(router)
REAL_RUN = router.run

INSTANCE_A = "11111111-1111-4111-8111-111111111111"
INSTANCE_B = "22222222-2222-4222-8222-222222222222"
BINDING_A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
BINDING_B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"


class RouterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for name, path in {
            "SITES": self.root / "sites",
            "STATE": self.root / "state",
            "WEBROOT": self.root / "acme",
            "LOCK": self.root / "router.lock",
            "REGISTRY": self.root / "instances.json",
        }.items():
            patcher = patch.object(router, name, path)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = patch.object(router, "EMAIL", "ops@example.org")
        patcher.start()
        self.addCleanup(patcher.stop)
        router.REGISTRY.write_text(json.dumps({
            INSTANCE_A: {"placement_revision": 1, "gateway_port": 18080},
            INSTANCE_B: {"placement_revision": 1, "gateway_port": 18081},
        }))
        self.run = patch.object(router, "run", return_value="").start()
        self.addCleanup(patch.stopall)
        self.cert_patch = patch.object(router, "certificate", return_value="2027-01-01T00:00:00Z")
        self.cert_patch.start()
        self.probe_patch = patch.object(router, "probe", return_value=None)
        self.probe_patch.start()
        self.redirect_probe_patch = patch.object(router, "probe_redirect", return_value=None)
        self.redirect_probe = self.redirect_probe_patch.start()

    def request(self, action="prepare", hostname="first.example.org", instance=INSTANCE_A, binding=BINDING_A):
        return {"action": action, "hostname": hostname, "instance_id": instance,
                "placement_revision": 1, "binding_id": binding}

    def test_two_installations_keep_distinct_routes_and_release_one(self):
        first = self.request()
        second = self.request(hostname="second.example.org", instance=INSTANCE_B, binding=BINDING_B)
        self.assertTrue(router.handle(first)["verified"])
        self.assertTrue(router.handle(second)["verified"])
        first_site, _ = router.paths(first["hostname"])
        second_site, _ = router.paths(second["hostname"])
        self.assertIn("127.0.0.1:18080", first_site.read_text())
        self.assertIn("127.0.0.1:18081", second_site.read_text())
        self.assertEqual(router.handle(self.request("release"))["released"], True)
        self.assertFalse(first_site.exists())
        self.assertTrue(second_site.exists())

    def test_ownership_query_counts_only_selected_placement_and_rejects_orphans(self):
        first = self.request()
        second = self.request(hostname="second.example.org", instance=INSTANCE_B, binding=BINDING_B)
        router.handle(first)
        router.handle(second)
        query = {"action": "owned_routes", "instance_id": INSTANCE_A, "placement_revision": 1}
        self.assertEqual(router.handle(query), {"count": 1})
        router.handle(self.request("release"))
        self.assertEqual(router.handle(query), {"count": 0})
        with self.assertRaisesRegex(RuntimeError, "stale or unknown"):
            router.handle(dict(query, placement_revision=2))
        registry = json.loads(router.REGISTRY.read_text())
        del registry[INSTANCE_A]
        router.REGISTRY.write_text(json.dumps(registry))
        self.assertEqual(router.handle(query), {"count": 0})
        orphan = router.SITES / "orphan.conf"
        orphan.write_text("server {}")
        with self.assertRaisesRegex(RuntimeError, "unowned route"):
            router.handle(query)

    def test_retry_does_not_renew_or_duplicate_active_route(self):
        request = self.request()
        router.handle(request)
        self.run.reset_mock()
        self.assertTrue(router.handle(request)["verified"])
        self.assertFalse(any(call.args[0] == "certbot" for call in self.run.call_args_list))

    def test_interrupted_prepare_checkpoint_reuses_binding_and_port(self):
        request = self.request()
        site, state_file = router.paths(request["hostname"])
        router.STATE.mkdir(parents=True)
        state_file.write_text(json.dumps({"binding_id": BINDING_A, "instance_id": INSTANCE_A,
                                          "placement_revision": 1, "gateway_port": 18080,
                                          "state": "preparing"}))
        site.parent.mkdir(parents=True)
        site.write_text(router.nginx_config(request["hostname"], BINDING_A, 18080, False))
        result = router.handle(request)
        self.assertTrue(result["verified"])
        self.assertEqual(json.loads(state_file.read_text())["state"], "active")
        self.assertIn("127.0.0.1:18080", site.read_text())

    def test_duplicate_warning_with_zero_exit_is_rejected(self):
        self.run.return_value = 'nginx: [warn] conflicting server name "first.example.org" on 0.0.0.0:80, ignored'
        with self.assertRaisesRegex(RuntimeError, "duplicate"):
            router.handle(self.request())

    def test_failed_reload_restores_previous_route_and_neighbor(self):
        first = self.request()
        second = self.request(hostname="second.example.org", instance=INSTANCE_B, binding=BINDING_B)
        router.handle(first)
        self.run.reset_mock()
        def fail_first_reload(*args):
            if args == ("systemctl", "reload", "nginx") and not getattr(fail_first_reload, "failed", False):
                fail_first_reload.failed = True
                raise RuntimeError("reload failed")
            return ""
        self.run.side_effect = fail_first_reload
        with self.assertRaisesRegex(RuntimeError, "reload failed"):
            router.handle(second)
        first_site, _ = router.paths(first["hostname"])
        second_site, _ = router.paths(second["hostname"])
        self.assertTrue(first_site.exists())
        self.assertFalse(second_site.exists())

    def test_failed_external_probe_restores_previous_route(self):
        first = self.request()
        second = self.request(hostname="second.example.org", instance=INSTANCE_B, binding=BINDING_B)
        router.handle(first)
        with patch.object(router, "probe", side_effect=RuntimeError("HTTPS route check failed")):
            with self.assertRaisesRegex(RuntimeError, "route check"):
                router.handle(second)
        first_site, _ = router.paths(first["hostname"])
        second_site, _ = router.paths(second["hostname"])
        self.assertTrue(first_site.exists())
        self.assertFalse(second_site.exists())

    def test_redirect_inspect_checks_certificate_target_and_https(self):
        old = self.request()
        new = self.request(hostname="new.example.org", binding=BINDING_B)
        router.handle(old)
        router.handle(new)
        router.handle(dict(self.request("redirect"), target_hostname=new["hostname"]))
        self.redirect_probe.reset_mock()
        self.assertTrue(router.handle(self.request("inspect"))["verified"])
        self.redirect_probe.assert_called_once_with(old["hostname"], new["hostname"])
        with patch.object(router, "probe_redirect", side_effect=RuntimeError("redirect failed")):
            with self.assertRaisesRegex(RuntimeError, "redirect failed"):
                router.handle(self.request("inspect"))
        _, target_state = router.paths(new["hostname"])
        changed = json.loads(target_state.read_text())
        changed["placement_revision"] = 2
        target_state.write_text(json.dumps(changed))
        with self.assertRaisesRegex(RuntimeError, "redirect target"):
            router.handle(self.request("inspect"))

    def test_restore_probe_failure_keeps_exact_previous_redirect_and_state(self):
        old = self.request()
        new = self.request(hostname="new.example.org", binding=BINDING_B)
        router.handle(old)
        router.handle(new)
        router.handle(dict(self.request("redirect"), target_hostname=new["hostname"]))
        site, state_file = router.paths(old["hostname"])
        before_site, before_state = site.read_bytes(), state_file.read_bytes()
        with patch.object(router, "probe", side_effect=RuntimeError("restore probe failed")):
            with self.assertRaisesRegex(RuntimeError, "restore probe failed"):
                router.handle(self.request("restore"))
        self.assertEqual(site.read_bytes(), before_site)
        self.assertEqual(state_file.read_bytes(), before_state)

    def test_mismatched_placement_cannot_release(self):
        router.handle(self.request())
        bad = self.request("release", instance=INSTANCE_B)
        with self.assertRaisesRegex(RuntimeError, "another placement"):
            router.handle(bad)

    def test_certificate_rejects_wrong_san_and_key_mismatch(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        with patch.object(router, "CERTS", cert_root), patch.object(router, "run", side_effect=REAL_RUN):
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 2)
            self.assertIn("Z", router.certificate("first.example.org"))
            self._make_certificate(cert_root, "first.example.org", "other.example.org", 2)
            with self.assertRaisesRegex(RuntimeError, "hostname"):
                router.certificate("first.example.org")
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 2)
            wrong = self.root / "wrong"
            self._make_certificate(cert_root, "wrong.example.org", "wrong.example.org", 2)
            wrong = cert_root / "wrong.example.org" / "privkey.pem"
            (cert_root / "first.example.org" / "privkey.pem").write_bytes(wrong.read_bytes())
            with self.assertRaises(ssl.SSLError):
                router.certificate("first.example.org")

    def test_certificate_rejects_expiring_within_one_day(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        with patch.object(router, "CERTS", cert_root), patch.object(router, "run", side_effect=REAL_RUN):
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 1)
            with self.assertRaisesRegex(RuntimeError, "openssl failed"):
                router.certificate("first.example.org")

    def test_probe_rejects_missing_or_wrong_binding_marker(self):
        self.probe_patch.stop()
        class Connection:
            def __init__(self, response):
                self.response = response
            def __enter__(self): return self
            def __exit__(self, *_): pass
            def sendall(self, _data): pass
            def recv(self, _size):
                result, self.response = self.response, b""
                return result
        class Context:
            def __init__(self, response): self.response = response
            def wrap_socket(self, _raw, server_hostname):
                assert server_hostname == "first.example.org"
                return Connection(self.response)
        for response in (b"HTTP/1.1 200 OK\r\n\r\n", b"HTTP/1.1 200 OK\r\nX-Delivest-Binding-Id: wrong\r\n\r\n"):
            with patch.object(router.ssl, "create_default_context", return_value=Context(response)), patch.object(router.socket, "create_connection", return_value=Connection(b"")):
                with self.assertRaisesRegex(RuntimeError, "route"):
                    router.probe("first.example.org", BINDING_A)
        good = f"HTTP/1.1 200 OK\r\nX-Delivest-Binding-Id: {BINDING_A}\r\n\r\n".encode()
        with patch.object(router.ssl, "create_default_context", return_value=Context(good)), patch.object(router.socket, "create_connection", return_value=Connection(b"")):
            router.probe("first.example.org", BINDING_A)

    def test_health_response_and_disconnected_client_do_not_stop_router(self):
        self.assertEqual(router.handle({"action": "health"}), {"ready": True})
        left, right = socket.socketpair()
        right.close()
        with patch.object(router.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=os.getuid())):
            router.serve_client(left)

    def _make_certificate(self, root, folder, san, days):
        target = root / folder
        target.mkdir(parents=True, exist_ok=True)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-days", str(days), "-keyout", str(target / "privkey.pem"),
                        "-out", str(target / "fullchain.pem"), "-subj", f"/CN={san}",
                        "-addext", f"subjectAltName=DNS:{san}"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    unittest.main()
