import importlib.util
import json
import os
import socket
import ssl
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


MODULE_PATH = Path(__file__).resolve().parents[1] / "deploy/router.py"
spec = importlib.util.spec_from_file_location("delivest_router", MODULE_PATH)
router = importlib.util.module_from_spec(spec)
spec.loader.exec_module(router)
REAL_RUN = router.run
TEST_CONFIG = router.test_config
# `patch` swaps a module name, and the real functions look their helpers up through
# that module, so these tests swap the module globals themselves.
openssl_module = router

INSTANCE_A = "11111111-1111-4111-8111-111111111111"
INSTANCE_B = "22222222-2222-4222-8222-222222222222"
BINDING_A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
BINDING_B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"


class RouterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        nginx_config = self.root / "nginx.conf"
        nginx_config.write_text("pid /run/nginx.pid;\nevents {}\nhttp {}\n")
        config_patcher = patch.object(router, "NGINX_CONFIG", nginx_config)
        config_patcher.start()
        self.addCleanup(config_patcher.stop)
        for name, path in {
            "SITES": self.root / "sites",
            "STATE": self.root / "state",
            "WEBROOT": self.root / "acme",
            "LOCK": self.root / "router.lock",
            "REGISTRY": self.root / "instances.json",
            "PROTECTION": self.root / "state/protection.json",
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
        self.config_patch = patch.object(router, "test_config", return_value="").start()
        self.addCleanup(patch.stopall)
        self.timeouts_patch = patch.object(router, "ROUTE_CHECK_TIMEOUTS", (0, 0, 0)).start()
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

    def ban_request(self):
        return {"action": "protection_http_apply_v1", "ban_id": "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
                "placement_id": INSTANCE_A, "instance_id": INSTANCE_A, "placement_revision": 1,
                "client_ip": "8.8.8.8", "scope": "route", "target": "first.example.org", "route": "staff_login",
                "reason": "login_abuse", "source": "bastion",
                "expires_at": (datetime.now(timezone.utc) + timedelta(minutes=5)).isoformat()}

    def test_http_protection_observe_and_isolation(self):
        router.handle(self.request())
        router.handle(self.request(hostname="second.example.org", instance=INSTANCE_B, binding=BINDING_B))
        ban = self.ban_request()
        self.assertEqual(router.handle(ban)["state"], "observed")
        self.assertEqual(router.handle(ban)["state"], "observed")
        self.assertNotIn("deny 8.8.8.8", router.paths("first.example.org")[0].read_text())
        self.assertEqual(router.handle({"action": "owned_routes", "instance_id": INSTANCE_A, "placement_revision": 1})["count"], 1)
        with self.assertRaisesRegex(RuntimeError, "different contents"):
            router.handle(dict(ban, client_ip="8.8.4.4"))
        with self.assertRaisesRegex(RuntimeError, "another placement"):
            router.handle({"action": "protection_http_revoke_v1", "ban_id": ban["ban_id"],
                           "placement_id": INSTANCE_B, "instance_id": INSTANCE_B, "placement_revision": 1})

    def test_http_protection_enforce_and_expiry(self):
        router.handle(self.request())
        site, _ = router.paths("first.example.org")
        with patch.object(router, "HTTP_ENFORCE", True), patch.dict(os.environ, {"DELIVEST_HTTP_PROTECTION_TRUSTED": "1.1.1.1/32"}):
            ban = self.ban_request()
            self.assertEqual(router.handle(ban)["state"], "active")
            config = site.read_text()
            self.assertIn("location = /staff/auth/log_in { deny 8.8.8.8", config)
            self.assertNotIn("location = /client/auth/call", config)
            self.assertNotIn("location / { deny", config)
            self.assertEqual(router.handle({"action": "protection_http_revoke_v1", "ban_id": ban["ban_id"],
                                            "placement_id": INSTANCE_A, "instance_id": INSTANCE_A,
                                            "placement_revision": 1})["state"], "revoked")
            self.assertNotIn("deny 8.8.8.8", site.read_text())
            ban = dict(ban, ban_id="dddddddd-dddd-4ddd-8ddd-dddddddddddd")
            router.handle(ban)
            bans = router.active_bans()
            bans[ban["ban_id"]]["expires_at"] = (datetime.now(timezone.utc) - timedelta(seconds=1)).isoformat()
            router.save_bans(bans)
            self.assertEqual(router.handle({"action": "protection_status_v1"})["bans"], [])
            self.assertNotIn("deny 8.8.8.8", site.read_text())

    def test_http_protection_rejects_bad_addresses_and_trusted_proxy(self):
        router.handle(self.request())
        for address in ("127.0.0.1", "8.8.8.8%bad", "8.8.8.8;", "ff02::1"):
            with self.assertRaises(ValueError):
                router.handle(dict(self.ban_request(), client_ip=address))
        with patch.dict(os.environ, {"DELIVEST_HTTP_PROTECTION_TRUSTED": "8.8.8.0/24"}):
            with self.assertRaises(ValueError):
                router.handle(self.ban_request())

    def test_http_observation_aggregates_without_ip(self):
        log = self.root / "access.log"
        now = datetime.now(timezone.utc).strftime("%d/%b/%Y:%H:%M:%S %z")
        log.write_text(f'8.8.8.8 - - [{now}] "POST /staff/auth/log_in HTTP/1.1" 403 0 "-" "-"\n'
                       f'8.8.4.4 - - [{now}] "POST /client/auth/call/abc/confirm HTTP/1.1" 200 0 "-" "-"\n')
        with patch.object(router, "AUTH_LOG", log):
            value = router.http_observations()
        self.assertEqual(value["routes"]["staff_login"], {"observed": 1, "rejected": 1})
        self.assertEqual(value["routes"]["client_otp"], {"observed": 1, "rejected": 0})
        self.assertNotIn("8.8.8.8", json.dumps(value))

    def test_protection_status_response_is_bounded(self):
        expiry = (datetime.now(timezone.utc) + timedelta(minutes=5)).isoformat()
        long_host = "a" * 63 + "." + "b" * 63 + "." + "c" * 63 + ".example.org"
        router.save_bans({str(number): {"id": str(number), "placement_id": INSTANCE_A,
                                       "client_ip": "8.8.8.8", "scope": "route", "target": long_host,
                                       "route": "staff_login", "reason": "login_abuse", "source": "bastion",
                                       "expires_at": expiry, "state": "active", "binding_id": BINDING_A}
                          for number in range(20)})
        with patch.object(router, "HTTP_ENFORCE", True), patch.object(router, "http_observations", return_value={}):
            value = router.handle({"action": "protection_status_v1"})
        self.assertEqual(value["http"]["active_bans"], 20)
        self.assertTrue(value["bans_truncated"])
        self.assertLess(len(json.dumps({"ok": value}).encode()), 8192)

    def test_visible_bans_helper_limits_count_and_bytes(self):
        compact = {str(number): {"id": str(number), "state": "active"} for number in range(21)}
        self.assertEqual(len(router.visible_bans(compact)[1]), 20)
        long_rows = {str(number): {"id": str(number), "state": "active", "target": "a" * 240}
                     for number in range(20)}
        self.assertLess(len(router.visible_bans(long_rows)[1]), 20)

    def test_new_active_ban_must_be_visible_for_manual_revoke(self):
        router.handle(self.request())
        first = self.ban_request()
        old = {}
        for number in range(20):
            ban_id = f"{number:08x}-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            old[ban_id] = dict(first, id=ban_id, binding_id=BINDING_A, state="active")
            old[ban_id].pop("action")
            old[ban_id].pop("ban_id")
            old[ban_id].pop("instance_id")
            old[ban_id].pop("placement_revision")
        router.save_bans(old)
        new = dict(first, ban_id="ffffffff-ffff-4fff-8fff-ffffffffffff")
        with patch.object(router, "HTTP_ENFORCE", True), patch.dict(os.environ, {"DELIVEST_HTTP_PROTECTION_TRUSTED": "1.1.1.1/32"}):
            with self.assertRaisesRegex(RuntimeError, "visibility capacity"):
                router.handle(new)
            self.assertNotIn(new["ban_id"], router.active_bans())
            # Old state remains readable and revocable, even when it exceeds the new limit.
            for old_id in old:
                revoked = router.handle({"action": "protection_http_revoke_v1", "ban_id": old_id,
                                         "placement_id": INSTANCE_A, "instance_id": INSTANCE_A,
                                         "placement_revision": 1})
                self.assertEqual(revoked["state"], "revoked")
                try:
                    result = router.handle(new)
                    break
                except RuntimeError as exc:
                    self.assertIn("visibility capacity", str(exc))
            self.assertEqual(result["state"], "active")
            self.assertIn(new["ban_id"], [ban["id"] for ban in router.handle({"action": "protection_status_v1"})["bans"]])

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
        with patch.object(router, "CERTS", cert_root), patch.object(router, "run", side_effect=REAL_RUN), \
                patch.object(router, "test_config", return_value=""):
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

    def stale_openssl(self):
        """Real OpenSSL except for the expiry probe, which reports a stale certificate."""
        def call(mode, *args):
            if "-checkend" in args:
                raise RuntimeError("openssl failed (x509 -checkend): Certificate will expire")
            return REAL_RUN("openssl", mode, *args)
        return patch.object(router, "openssl", side_effect=call)

    def test_certificate_rejects_expiring_within_one_day(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        expiring = subprocess.CompletedProcess(
            ["openssl"], 0, "", "x509: Certificate will expire\n" if False else "")
        expiring = subprocess.CompletedProcess(["openssl"], 0, "", "Certificate will expire\n")

        def openssl_mode(mode, *args):
            if "-checkend" in args:
                return expiring.stdout + expiring.stderr
            return REAL_RUN("openssl", mode, *args)

        self._make_certificate(cert_root, "first.example.org", "first.example.org", 1)
        with patch.object(router, "CERTS", cert_root), \
                patch.object(router, "openssl", side_effect=openssl_mode):
            with self.assertRaisesRegex(RuntimeError, "expires within one day"):
                router.certificate("first.example.org")
        with patch.object(router, "CERTS", cert_root), self.stale_openssl():
            with self.assertRaisesRegex(RuntimeError, "expires within one day"):
                router.certificate("first.example.org")

    def test_certificate_accepts_valid_pair_and_rejects_wrong_san(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        with patch.object(router, "CERTS", cert_root):
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 30)
            self.assertIn("Z", router.certificate("first.example.org"))
            openssl = router.openssl
            self.assertIn("does match certificate", openssl("x509", "-in",
                          str(cert_root / "first.example.org" / "fullchain.pem"), "-checkhost", "first.example.org"))
            self.assertIn("will not expire", openssl("x509", "-in",
                          str(cert_root / "first.example.org" / "fullchain.pem"), "-checkend", "86400"))
            self._make_certificate(cert_root, "other.example.org", "other.example.org", 30)
            # OpenSSL 3.0 exits successfully for a hostname mismatch, while newer
            # versions can return a nonzero status. The certificate check must
            # reject both forms of the same result.
            (cert_root / "first.example.org" / "fullchain.pem").write_bytes(
                (cert_root / "other.example.org" / "fullchain.pem").read_bytes())
            with self.assertRaisesRegex(RuntimeError, "hostname does not match"):
                router.certificate("first.example.org")
            with self.assertRaises(RuntimeError):
                openssl("x509", "-in", str(cert_root / "missing.pem"), "-checkend", "86400")

    def test_stale_certificate_can_be_replaced_but_wrong_key_is_not_reissued(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        configs = []

        def fake_certbot(*args):
            configs.append(args[0])
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 30)

        # The first attempt sees the stale pair; the issued one is fresh.
        stale_until_issued = {"done": False}

        def openssl_mode(mode, *args):
            if "-checkend" in args and not stale_until_issued["done"]:
                raise RuntimeError("openssl failed (x509 -checkend): Certificate will expire")
            return REAL_RUN("openssl", mode, *args)

        def issue(*args):
            fake_certbot(*args)
            stale_until_issued["done"] = True

        with patch.object(router, "CERTS", cert_root), \
                patch.object(router, "openssl", side_effect=openssl_mode), \
                patch.object(router, "test_config", return_value=""), \
                patch.object(router, "certbot", side_effect=issue):
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 1)
            self.assertTrue(router.handle(self.request())["verified"])
            self.assertEqual(configs, ["certonly"])
        with patch.object(router, "CERTS", cert_root), \
                patch.object(router, "test_config", return_value=""), \
                patch.object(router, "certbot", side_effect=fake_certbot):
            self._make_certificate(cert_root, "other.example.org", "other.example.org", 30)
            (cert_root / "first.example.org" / "privkey.pem").write_bytes(
                (cert_root / "other.example.org" / "privkey.pem").read_bytes())
            with self.assertRaises(ssl.SSLError):
                router.handle(self.request("prepare"))
            self.assertEqual(configs, ["certonly"])
            _, state_file = router.paths("first.example.org")
            self.assertEqual(json.loads(state_file.read_text())["state"], "active")

    def test_missing_certificate_is_issued_before_https_route(self):
        with patch.object(router, "certificate", side_effect=[RuntimeError("certificate missing"),
                                                                 "2027-01-01T00:00:00Z"]), \
                patch.object(router, "certbot", return_value="") as issue:
            self.assertTrue(router.handle(self.request())["verified"])
            issue.assert_called_once()

    def test_stale_certificate_after_issuance_rolls_back_completely(self):
        self.cert_patch.stop()
        cert_root = self.root / "certs"
        with patch.object(router, "CERTS", cert_root), self.stale_openssl(), \
                patch.object(router, "test_config", return_value=""), \
                patch.object(router, "certbot", return_value=""):
            self._make_certificate(cert_root, "first.example.org", "first.example.org", 1)
            with self.assertRaisesRegex(RuntimeError, "did not produce a usable certificate"):
                router.handle(self.request())
            site, state_file = router.paths("first.example.org")
            self.assertFalse(site.exists())
            self.assertFalse(state_file.exists())

    def test_stale_certificate_replacing_previous_route_keeps_previous_route(self):
        cert_root = self.root / "certs"
        self.cert_patch.stop()
        with patch.object(router, "CERTS", cert_root):
            self._make_certificate(cert_root, "old.example.org", "old.example.org", 30)
            router.handle(self.request(hostname="old.example.org"))
        old_site, old_state = router.paths("old.example.org")
        before_site, before_state = old_site.read_bytes(), old_state.read_bytes()
        with patch.object(router, "CERTS", cert_root), self.stale_openssl(), \
                patch.object(router, "test_config", return_value=""), \
                patch.object(router, "certbot", return_value=""):
            with self.assertRaisesRegex(RuntimeError, "expires within one day"):
                router.handle(self.request(hostname="old.example.org"))
        self.assertEqual(old_site.read_bytes(), before_site)
        self.assertEqual(old_state.read_bytes(), before_state)

    def test_route_probe_waits_for_reload_and_reports_last_failure(self):
        failures = []

        def flaky():
            if len(failures) < 2:
                failures.append(1)
                raise RuntimeError("HTTPS route check failed")

        with patch.object(router, "ROUTE_CHECK_TIMEOUTS", (0, 0, 0)):
            router.wait_for_probe(flaky)
        self.assertEqual(len(failures), 2)
        with patch.object(router, "ROUTE_CHECK_TIMEOUTS", (0, 0)), \
                patch.object(router, "probe", side_effect=RuntimeError("HTTPS route check failed")):
            with self.assertRaisesRegex(RuntimeError, "route check failed after reload"):
                router.wait_for_probe(lambda: router.probe("first.example.org", BINDING_A))

    def test_config_check_and_certbot_use_temporary_directories(self):
        saved_run, saved_subprocess = router.run, router.subprocess.run
        calls = []
        tested_configs = []

        def fake(*args, **kwargs):
            calls.append((args, kwargs))
            if args[0][0] == "nginx":
                tested_configs.append(Path(args[0][args[0].index("-c") + 1]).read_text())
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        def failing(message):
            def call(*args, **kwargs):
                return SimpleNamespace(returncode=1, stdout="", stderr=f"nginx: [emerg] {message}")
            return call

        # The check and certbot call subprocess directly, so the module global is the seam.
        self.config_patch.stop()
        try:
            router.subprocess.run = fake
            TEST_CONFIG()
            nginx_call = calls.pop()
            router.subprocess.run = saved_subprocess
            self.run.stop()
            router.run = fake
            router.certbot("renew", "--cert-name", "first.example.org")
            for message, expected in {
                "open() \"/var/lib/nginx/body\" failed": "filesystem is not writable",
                "No space left on device": "no disk space",
                "unexpected end of file": "invalid configuration",
            }.items():
                router.subprocess.run = failing(message)
                with self.assertRaisesRegex(RuntimeError, expected):
                    TEST_CONFIG()
        finally:
            router.run, router.subprocess.run = saved_run, saved_subprocess
            self.config_patch = patch.object(router, "test_config", return_value="")
        self.assertEqual(len(calls), 1)
        certbot_call = calls[0]
        self.assertEqual(nginx_call[0][0][:3], ["nginx", "-t", "-p"])
        self.assertTrue(nginx_call[1]["env"]["TMPDIR"].endswith("client_body_temp"))
        command = certbot_call[0]
        self.assertEqual(command[:3], ("certbot", "renew", "--cert-name"))
        work, logs = command[command.index("--work-dir") + 1], command[command.index("--logs-dir") + 1]
        self.assertTrue(work.endswith("letsencrypt-work") and logs.endswith("letsencrypt-logs"))
        self.assertNotIn("pid /run/nginx.pid", tested_configs[0])
        self.assertIn("nginx.pid;", tested_configs[0])

    def test_certbot_passes_flat_arguments_to_subprocess(self):
        completed = SimpleNamespace(returncode=0, stdout="certbot 2.9.0", stderr="")
        with patch.object(router, "run", REAL_RUN), \
                patch.object(router.subprocess, "run", return_value=completed) as command:
            router.certbot("--version")
        argv = command.call_args.args[0]
        self.assertEqual(argv[:2], ["certbot", "--version"])
        self.assertTrue(all(isinstance(arg, str) for arg in argv))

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
