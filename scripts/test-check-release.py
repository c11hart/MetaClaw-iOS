"""Exercise the staged file and Git history checks in disposable repositories."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class ReleaseCheckTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "source"
        self.root.mkdir()
        self.git("init", "-q")
        self.git("config", "user.name", "Example Contributor")
        self.git("config", "user.email", "contributor@example.org")
        self.git("config", "commit.gpgsign", "false")
        (self.root / "scripts").mkdir()
        self.checker = Path("scripts/check-release.py")
        shutil.copyfile(Path(__file__).with_name(self.checker.name), self.root / self.checker)
        self.git("add", "--", str(self.checker))
        self.git("commit", "-qm", "Add checker")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

    def check(self, *args, blocked_by=None):
        result = subprocess.run([sys.executable, str(self.checker), *args], cwd=self.root,
                                text=True, capture_output=True)
        if blocked_by:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(blocked_by, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_only_staged_content_is_checked(self):
        f = self.root / "example.txt"
        f.write_text("staged sample")
        self.git("add", "--", f.name)
        f.write_text("Bearer " + "x" * 30)
        self.check("--history")
        self.git("add", "--", f.name)
        result = self.check(blocked_by="possible API token")
        self.assertNotIn("x" * 30, result.stderr)

    def test_same_blob_at_a_private_path_in_past_commit(self):
        (self.root / "Config").mkdir()
        old = "Config/Local.xcconfig"
        (self.root / old).write_text("// placeholder")
        self.git("add", "--", old)
        self.git("commit", "-qm", "Include a local file")
        self.git("mv", old, "Config/Local.example.xcconfig")
        self.git("commit", "-qm", "Move to a shareable path")
        self.check()
        self.check("--history", blocked_by=old)

    def test_shallow_checkout_cannot_claim_a_full_review(self):
        clone = self.root.parent / "shallow"
        self.git("clone", "--quiet", "--depth", "1", self.root.as_uri(), str(clone))
        self.root = clone
        self.check()
        self.check("--history", blocked_by="full clone")


if __name__ == "__main__":
    unittest.main()
