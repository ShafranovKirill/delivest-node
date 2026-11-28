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


if __name__ == "__main__":
    unittest.main()
