import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


INSTALLER = Path(__file__).resolve().parents[1] / 'scripts/install.sh'


class InstallerTests(unittest.TestCase):
    def run_installer(self, arch, digest):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            commands = {
                'uname': 'echo Linux "$ARCH"',
                'id': 'echo 1000',
                'systemctl': 'exit 1',
                'curl': '''for file do :; done
                case "$file" in
                    SHA256SUMS) printf '%s  silphroad-linux-arm64\\n' "$DIGEST" > "$file" ;;
                    silphroad-linux-arm64) printf client > "$file" ;;
                    *) exit 1 ;;
                esac''',
                'sudo': 'test -x "$1" && test "$2" = install && touch "$HOME/installed"',
            }
            for name, command in commands.items():
                path = home / name
                path.write_text('#!/bin/sh\n' + command + '\n')
                path.chmod(0o700)
            env = dict(os.environ, HOME=tmp, PATH=tmp + ':' + os.environ['PATH'],
                       ARCH=arch, DIGEST=digest)
            result = subprocess.run(['sh'], input=INSTALLER.read_bytes(), env=env, capture_output=True)
            self.assertFalse(list(home.glob('.silphroad-install.*')))
            return result.returncode, (home / 'installed').exists()

    def test_install_verified_arm64(self):
        digest = hashlib.sha256(b'client').hexdigest()
        self.assertEqual(self.run_installer('aarch64', digest), (0, True))

    def test_reject_corrupt_download_before_sudo(self):
        code, installed = self.run_installer('aarch64', '0' * 64)
        self.assertNotEqual(code, 0)
        self.assertFalse(installed)
