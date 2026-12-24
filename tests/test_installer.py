import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


INSTALLER = Path(__file__).resolve().parents[1] / 'scripts/install.sh'


class InstallerTests(unittest.TestCase):
    def run_installer(self, arch, digest='', dist=None):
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
            if dist:
                commands['curl'] = '''while [ "$#" -gt 3 ]; do shift; done
                test "$1" = "https://github.com/sharkkhq/silphroad/releases/latest/download/$3" &&
                test "$2" = -o && cp "$DIST/$3" "$3"'''
                commands['sudo'] = '''test -x "$1" && test "$2" = install &&
                cmp "$DIST/$ASSET" "$1" && touch "$HOME/installed"'''
            for name, command in commands.items():
                path = home / name
                path.write_text('#!/bin/sh\n' + command + '\n')
                path.chmod(0o700)
            env = dict(os.environ, HOME=tmp, PATH=tmp + ':' + os.environ['PATH'],
                       ARCH=arch, DIGEST=digest)
            if dist:
                asset = 'silphroad-linux-arm64' if arch == 'aarch64' else 'silphroad-linux-x86_64'
                env.update(DIST=str(Path(dist).resolve()), ASSET=asset)
            result = subprocess.run(['sh'], input=INSTALLER.read_bytes(), env=env, capture_output=True)
            if dist:
                self.assertEqual(result.returncode, 0, result.stderr.decode())
            self.assertFalse(list(home.glob('.silphroad-install.*')))
            return result.returncode, (home / 'installed').exists()

    @unittest.skipUnless(os.getenv('RELEASE_DIST'), 'requires packaged release assets')
    def test_packaged_clients(self):
        for arch in ('x86_64', 'aarch64'):
            with self.subTest(arch=arch):
                self.assertEqual(self.run_installer(arch, dist=os.environ['RELEASE_DIST']), (0, True))

    def test_install_verified_arm64(self):
        digest = hashlib.sha256(b'client').hexdigest()
        self.assertEqual(self.run_installer('aarch64', digest), (0, True))

    def test_reject_corrupt_download_before_sudo(self):
        code, installed = self.run_installer('aarch64', '0' * 64)
        self.assertNotEqual(code, 0)
        self.assertFalse(installed)
