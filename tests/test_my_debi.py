"""Exercise the wrapper with only local fake executables; never install or reboot."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "my_debi.sh"


class InstallerTests(unittest.TestCase):
    def test_failed_download_cannot_execute_an_old_file(self):
        self.check_download(succeeds=False)

    def test_success_keeps_password_off_wrapper_output(self):
        self.check_download(succeeds=True)

    def check_download(self, succeeds):
        with tempfile.TemporaryDirectory() as temporary:
            cwd = Path(temporary)
            commands = cwd / "bin"
            commands.mkdir()
            (cwd / "debi.sh").write_text("touch must-not-execute\n")
            stubs = {
                "sleep": "exit 0\n",
                "shutdown": 'touch reboot-requested\n',
                "curl": (
                    'while [ "$1" != --output ]; do shift; done; shift\n'
                    """printf '%s\\n' 'test "$*" != "" && touch installed' > "$1"\n"""
                    if succeeds else "exit 22\n"
                ),
            }
            for name, source in stubs.items():
                path = commands / name
                path.write_text("#!/bin/sh\n" + source)
                path.chmod(0o700)
            env = {**os.environ, "PATH": str(commands) + ":" + os.environ["PATH"]}
            result = subprocess.run(
                ["bash", str(SCRIPT), "--ip", "192.0.2.1/24", "--gateway", "192.0.2.254",
                 "--no-cloud-kernel", "--user", "fixture", "--password", "mock-password"],
                cwd=cwd, env=env, capture_output=True, text=True, timeout=5,
            )
            self.assertNotIn("mock-password", result.stdout + result.stderr)
            self.assertFalse((cwd / "must-not-execute").exists())
            self.assertEqual(result.returncode, 0 if succeeds else 1, result.stderr)
            self.assertEqual((cwd / "installed").exists(), succeeds)
            self.assertEqual((cwd / "reboot-requested").exists(), succeeds)
