import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "priv/backup-database.py"
spec = importlib.util.spec_from_file_location("backup_database", SCRIPT)
database = importlib.util.module_from_spec(spec)
spec.loader.exec_module(database)


class DatabaseBackupTests(unittest.TestCase):
    def test_online_dump_streams_custom_format_from_selected_project(self):
        with tempfile.TemporaryDirectory() as work:
            project = Path(work)
            compose = project / "docker-compose.yml"
            env = project / ".env"
            compose.write_text("services: {}")
            env.write_text("DB_PASSWORD=private")
            instance = {"project_dir": str(project), "project_name": "delivest-one",
                        "compose_files": [str(compose)], "env_file": str(env), "gateway_port": 18080}
            destination = project / "database.dump"

            def fake_run(args, **kwargs):
                self.assertEqual(args[:4], ["docker", "compose", "-p", "delivest-one"])
                self.assertEqual(args[-6:], ["exec", "-T", "postgres", "sh", "-c",
                                             'exec pg_dump --format=custom --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"'])
                self.assertNotIn("private", " ".join(args))
                self.assertEqual(kwargs["env"]["COMPOSE_PROJECT_NAME"], "delivest-one")
                self.assertEqual(kwargs["env"]["GATEWAY_PORT"], "18080")
                kwargs["stdout"].write(b"PGDMP" + b"valid fixture")

            with patch.object(database.subprocess, "run", side_effect=fake_run):
                result = database.capture(instance, destination)
            self.assertEqual(result["size"], destination.stat().st_size)
            self.assertEqual(destination.read_bytes()[:5], b"PGDMP")


if __name__ == "__main__":
    unittest.main()
