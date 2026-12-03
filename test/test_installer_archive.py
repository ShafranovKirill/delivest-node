import io
import pathlib
import subprocess
import tarfile
import tempfile
import unittest


INSTALLER = pathlib.Path(__file__).resolve().parents[1] / "deploy/install-node.sh"


def extraction_code():
    script = INSTALLER.read_text()
    start = script.index('python3 - "$work/release.tar.gz" "$work/unpacked" <<\'PY\'\n')
    start = script.index("\n", start) + 1
    end = script.index("\nPY\n", start)
    return script[start:end]


def permission_code():
    script = INSTALLER.read_text()
    start = script.index('  python3 - "$root" <<\'PY\'\n')
    start = script.index("\n", start) + 1
    end = script.index("\nPY\n", start)
    return script[start:end]


class InstallerArchiveTest(unittest.TestCase):
    def make_archive(self, name, link=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        archive = root / "release.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            entry = tarfile.TarInfo(name)
            if link is None:
                payload = b"safe"
                entry.size = len(payload)
                tar.addfile(entry, io.BytesIO(payload))
            else:
                entry.type = tarfile.SYMTYPE
                entry.linkname = link
                tar.addfile(entry)
        return root, archive

    def extract(self, archive, destination):
        destination.mkdir()
        return subprocess.run(["python3", "-", str(archive), str(destination)],
                              input=extraction_code(), text=True, capture_output=True)

    def test_valid_root_extracts(self):
        root, archive = self.make_archive("delivest_node/README.md")
        result = self.extract(archive, root / "out")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((root / "out/delivest_node/README.md").read_text(), "safe")

    def test_traversal_and_foreign_root_are_rejected(self):
        for name in ("delivest_node/../../etc/passwd", "other_service/file"):
            with self.subTest(name=name):
                root, archive = self.make_archive(name)
                self.assertNotEqual(self.extract(archive, root / "out").returncode, 0)

    def test_escaping_symlink_is_rejected(self):
        root, archive = self.make_archive("delivest_node/escape", "/etc/passwd")
        self.assertNotEqual(self.extract(archive, root / "out").returncode, 0)

    def test_checksum_mismatch_is_rejected(self):
        root, archive = self.make_archive("delivest_node/README.md")
        result = subprocess.run(["sha256sum", "--check", "--status"],
                                cwd=root, input=f"{'0' * 64}  {archive.name}\n", text=True)
        self.assertNotEqual(result.returncode, 0)


class InstallerPermissionsTest(unittest.TestCase):
    def make_release(self, files, directories=()):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        for name in directories:
            path = root / name
            path.mkdir(parents=True, exist_ok=True)
            path.chmod(0o700)
        for name, mode in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x")
            path.chmod(mode)
        return root

    def normalize(self, root):
        return subprocess.run(["python3", "-", str(root)], input=permission_code(),
                              text=True, capture_output=True)

    def test_private_directories_and_files_become_service_readable(self):
        root = self.make_release(
            files={
                "delivest_node/lib/delivest_node-0.1.0/ebin/delivest_node.app": 0o600,
                "delivest_node/bin/delivest_node": 0o700,
                "delivest_node/releases/0.1.0/start.boot": 0o600,
            },
            directories=("delivest_node", "delivest_node/lib/delivest_node-0.1.0",
                         "delivest_node/lib/delivest_node-0.1.0/ebin"),
        )
        result = self.normalize(root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((root / "delivest_node").stat().st_mode & 0o777, 0o750)
        ebin = root / "delivest_node/lib/delivest_node-0.1.0/ebin"
        self.assertEqual(ebin.stat().st_mode & 0o777, 0o750)
        self.assertEqual((ebin / "delivest_node.app").stat().st_mode & 0o777, 0o640)
        self.assertEqual((root / "delivest_node/bin/delivest_node").stat().st_mode & 0o777, 0o750)
        self.assertEqual((root / "delivest_node/releases/0.1.0/start.boot").stat().st_mode & 0o777, 0o640)
        self.assertFalse((root / "delivest_node/lib/delivest_node-0.1.0/ebin").stat().st_mode & 0o002)

    def test_world_write_is_removed_and_nothing_stays_group_writable(self):
        root = self.make_release(files={"delivest_node/README.md": 0o666})
        self.assertEqual(self.normalize(root).returncode, 0, "normalisation runs before the guard")
        self.assertEqual((root / "delivest_node/README.md").stat().st_mode & 0o777, 0o640)
        self.assertFalse(any(path.stat().st_mode & 0o022 for path in root.rglob("*")))

    def test_symlink_targets_are_left_alone(self):
        root = self.make_release(files={"delivest_node/README.md": 0o600})
        (root / "delivest_node/latest").symlink_to("README.md")
        self.assertEqual(self.normalize(root).returncode, 0)
        self.assertTrue((root / "delivest_node/latest").is_symlink())


if __name__ == "__main__":
    unittest.main()
