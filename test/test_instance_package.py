import gzip
import hashlib
from io import BytesIO
import importlib.util
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "priv/install-instance-package.py"
spec = importlib.util.spec_from_file_location("instance_package", SCRIPT)
package = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package)


class InstancePackageTest(unittest.TestCase):
    def setUp(self):
        self.version = "1.2.3"
        self.images = {name: "sha256:" + char * 64 for name, char in (("server", "a"), ("client", "b"))}
        self.manifest = {"schema_version": 2, "version": self.version, "root_sha": "c" * 40,
                         "gitlinks": {"server": "d" * 40, "client": "e" * 40}, "images": self.images}
        self.contents = {
            "release-manifest.json": json.dumps(self.manifest).encode(),
            "docker-compose.yml": ("services:\n  server:\n    image: ${DELIVEST_SERVER_IMAGE:-ghcr.io/shafranovkirill/delivest-server@" + self.images["server"] + "}\n"
                                   "  client:\n    image: ${DELIVEST_CLIENT_IMAGE:-ghcr.io/shafranovkirill/delivest-client@" + self.images["client"] + "}\n").encode(),
            "deploy/nginx/gateway.conf.template": b"server { listen 80; }\n",
        }

    def archive(self, link=False):
        buffer = BytesIO()
        with gzip.GzipFile(fileobj=buffer, mode="wb") as zipped:
            with tarfile.open(fileobj=zipped, mode="w") as tar:
                for name, data in self.contents.items():
                    entry = tarfile.TarInfo(name)
                    entry.type = tarfile.SYMTYPE if link and name == "docker-compose.yml" else tarfile.REGTYPE
                    entry.linkname = "/etc/passwd" if entry.type == tarfile.SYMTYPE else ""
                    entry.size = len(data) if entry.isfile() else 0
                    tar.addfile(entry, BytesIO(data) if entry.isfile() else None)
        return buffer.getvalue()

    def test_verified_archive_rejects_wrong_digest_and_symlink(self):
        data = self.archive()
        digest = hashlib.sha256(data).hexdigest()
        contents, manifest = package.verified_contents(data, self.version, digest)
        self.assertEqual(contents, self.contents)
        self.assertEqual(manifest, self.manifest)
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            package.verified_contents(data, self.version, "0" * 64)
        linked = self.archive(link=True)
        with self.assertRaisesRegex(ValueError, "unsafe"):
            package.verified_contents(linked, self.version, hashlib.sha256(linked).hexdigest())

    def test_manifest_and_compose_cannot_disagree(self):
        self.contents["docker-compose.yml"] = self.contents["docker-compose.yml"].replace(b"a" * 64, b"f" * 64)
        data = self.archive()
        with self.assertRaisesRegex(ValueError, "image differs"):
            package.verified_contents(data, self.version, hashlib.sha256(data).hexdigest())

    def test_retry_reuses_exact_files_and_rejects_corruption(self):
        archive = self.archive()
        digest = hashlib.sha256(archive).hexdigest()
        with tempfile.TemporaryDirectory() as temp:
            destination = Path(temp) / "release"
            with patch.object(package.urllib.request, "urlopen") as open_url:
                open_url.return_value.__enter__.return_value.read.return_value = archive
                package.install("https://github.com/example/release.tar.gz", self.version, digest, destination)
            self.assertEqual(package.install("https://github.com/example/release.tar.gz", self.version, digest, destination), self.manifest)
            (destination / "docker-compose.yml").write_text("tampered")
            with self.assertRaisesRegex(ValueError, "installed release differs"):
                package.install("https://github.com/example/release.tar.gz", self.version, digest, destination)

    def test_upgrade_policy_is_optional_for_install_and_validated_when_present(self):
        self.assertNotIn("managed-upgrade.json", package.verified_contents(
            self.archive(), self.version, hashlib.sha256(self.archive()).hexdigest())[0])
        policy = {"base_version": "1.2.2", "base_server_sha": "f" * 40,
                  "candidate_server_sha": self.manifest["gitlinks"]["server"],
                  "compatibility": "compatible"}
        self.contents["managed-upgrade.json"] = json.dumps(policy).encode()
        archive = self.archive()
        contents, _ = package.verified_contents(archive, self.version, hashlib.sha256(archive).hexdigest())
        self.assertEqual(json.loads(contents["managed-upgrade.json"]), policy)
        policy["candidate_server_sha"] = "0" * 40
        self.contents["managed-upgrade.json"] = json.dumps(policy).encode()
        archive = self.archive()
        with self.assertRaisesRegex(ValueError, "upgrade policy"):
            package.verified_contents(archive, self.version, hashlib.sha256(archive).hexdigest())


if __name__ == "__main__":
    unittest.main()
