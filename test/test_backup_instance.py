import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "priv/backup-instance.py"
spec = importlib.util.spec_from_file_location("backup_instance", SCRIPT)
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class BackupInstanceTests(unittest.TestCase):
    def test_archive_has_exact_project_files_and_four_volumes(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            project = root / "project"
            (project / "release").mkdir(parents=True)
            (project / "deploy/nginx").mkdir(parents=True)
            (project / "docker-compose.yml").write_text("services: {}")
            (project / ".env").write_text("SECRET=private")
            (project / "reservation.json").write_text("{}")
            (project / "release/release-manifest.json").write_text(json.dumps({"version": "1.24.0"}))
            (project / "release/.package-sha256").write_text("a" * 64)
            (project / "deploy/nginx/gateway.conf.template").write_text("server {}")
            instance = {"instance_id": "id", "project_name": "delivest-id", "project_dir": str(project), "placement_revision": 1}
            config = {"volumes": {key: {"name": "delivest-id_" + key} for key in backup.VOLUMES}}
            destination = root / "output/snapshot.tar.gz"

            def fake_run(args, **kwargs):
                if args[:3] == ["docker", "volume", "inspect"]:
                    key = args[3].removeprefix("delivest-id_")
                    labels = {"com.docker.compose.project": "delivest-id", "com.docker.compose.volume": key}
                    return type("Result", (), {"stdout": json.dumps([{"Labels": labels}]).encode()})()
                if args[:2] == ["docker", "run"]:
                    content = io.BytesIO()
                    with tarfile.open(fileobj=content, mode="w") as archive:
                        payload = b"data"
                        entry = tarfile.TarInfo("./marker")
                        entry.size = len(payload)
                        archive.addfile(entry, io.BytesIO(payload))
                    kwargs["stdout"].write(content.getvalue())
                    return None
                raise AssertionError(args)

            with patch.object(backup.subprocess, "run", side_effect=fake_run):
                result = backup.export(instance, config, destination, "2026-11-28T00:00:00Z")

            self.assertEqual(result["release_version"], "1.24.0")
            self.assertEqual(result["size"], destination.stat().st_size)
            with tarfile.open(destination, "r:gz") as archive:
                names = set(archive.getnames())
                self.assertEqual(names, {"manifest.json"} | {"project/" + name for name, _ in backup.PROJECT_FILES} | {"volumes/" + name + ".tar" for name in backup.VOLUMES})
                manifest = json.load(archive.extractfile("manifest.json"))
                self.assertEqual(manifest["schema_version"], 1)
                self.assertEqual(manifest["release_version"], "1.24.0")
                self.assertEqual(set(manifest["files"]), names - {"manifest.json"})
                self.assertEqual(archive.extractfile("project/.env").read(), b"SECRET=private")


if __name__ == "__main__":
    unittest.main()
