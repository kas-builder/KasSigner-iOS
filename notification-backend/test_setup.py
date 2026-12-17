"""Exercise installer helpers with fake package managers; never install packages."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).with_name('manage.sh').read_text()
HELPERS = SOURCE[SOURCE.index('notification_ensure_qrencode()'):SOURCE.index('case "${1:-install}" in')]
PAIRING = json.dumps(dict(service='kassigner-notifications', url='http://fixture.local:8765',
                         token='fixture-token-' + 'x' * 40))
RENDERER = '''#!/bin/bash
printf '%s' "$*" > "$MOCK_QR_ARGS"
IFS= read -r -d '' notification_input || true
printf '%s' "$notification_input" > "$MOCK_QR_INPUT"
printf 'Fixture QR rendered\\n'
'''


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'; self.bin.mkdir()
        self.env = dict(os.environ, PATH=str(self.bin), MOCK_BIN=str(self.bin),
            MOCK_UID='1000', MOCK_LOG=str(self.root/'packages'), MOCK_ADMIN_LOG=str(self.root/'admin'),
            MOCK_QR_INPUT=str(self.root/'qr-input'), MOCK_QR_ARGS=str(self.root/'qr-args'),
            MOCK_RENDERER=RENDERER, MOCK_PAIRING=PAIRING, MOCK_INSTALL_FAIL='0')
        self.write('id','printf "%s\\n" "$MOCK_UID"\n')
        self.write('python3','printf "%s\\n" "$MOCK_PAIRING"\n')

    def tearDown(self):
        self.temp.cleanup()

    def write(self,name,script):
        path = self.bin/name
        path.write_text(script if script.startswith('#!') else '#!/bin/bash\n'+script)
        path.chmod(0o700)

    def manager(self,name='apt-get',sudo=True):
        self.write(name, '''printf '%s\\n' "$*" >> "$MOCK_LOG"
if [[ "$MOCK_INSTALL_FAIL" == 1 ]]; then exit 1; fi
if [[ "$*" != update ]]; then
  printf '%s' "$MOCK_RENDERER" > "$MOCK_BIN/qrencode"
  /bin/chmod 700 "$MOCK_BIN/qrencode"
fi
''')
        if sudo:
            self.write('sudo','printf "%s\\n" "$*" >> "$MOCK_ADMIN_LOG"\n"$@"\n')

    def run_helper(self,body):
        return subprocess.run(['/bin/bash','-c','set -euo pipefail\n'+HELPERS+
            '\nnotification_app_dir=/fixture\n'+body],env=self.env,capture_output=True,text=True)

    def test_existing_renderer_skips_install(self):
        self.write('qrencode',RENDERER); self.manager()
        result = self.run_helper('notification_ensure_qrencode; notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertFalse((self.root/'packages').exists())
        self.assertEqual((self.root/'qr-input').read_text(),PAIRING)

    def test_debian_install_then_render_complete_pairing(self):
        self.manager()
        result = self.run_helper('notification_ensure_qrencode; notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual((self.root/'packages').read_text().splitlines(),
            ['update','install -y --no-install-recommends qrencode'])
        self.assertEqual((self.root/'qr-input').read_text(),PAIRING)
        self.assertEqual((self.root/'qr-args').read_text(),'-t UTF8 -l M -m 4')
        self.assertIn(PAIRING,result.stdout)
        self.assertIn('Scan this QR',result.stdout)
        self.assertIn('apt-get update',(self.root/'admin').read_text())

    def test_root_uses_package_manager_directly(self):
        self.manager(); self.env['MOCK_UID']='0'
        result = self.run_helper('notification_ensure_qrencode')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertFalse((self.root/'admin').exists())

    def test_failed_install_still_prints_pasteable_code(self):
        self.manager(); self.env['MOCK_INSTALL_FAIL']='1'
        result = self.run_helper('if ! notification_ensure_qrencode; then printf "Install unavailable\\n"; fi; notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn(PAIRING,result.stdout)
        self.assertIn('unavailable',result.stdout)

    def test_no_admin_access_has_paste_fallback(self):
        self.manager(sudo=False)
        result = self.run_helper('if ! notification_ensure_qrencode; then :; fi; notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('administrator access',result.stdout)
        self.assertIn(PAIRING,result.stdout)
        self.assertFalse((self.root/'packages').exists())

    def test_unknown_package_manager_has_paste_fallback(self):
        result = self.run_helper('if ! notification_ensure_qrencode; then :; fi; notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('No supported package manager',result.stdout)
        self.assertIn(PAIRING,result.stdout)

    def test_other_supported_package_managers(self):
        for manager,expected in [('dnf','install -y qrencode'),('pacman','-S --needed --noconfirm qrencode'),
                                 ('zypper','--non-interactive install qrencode')]:
            with self.subTest(manager=manager):
                # A separate helper process with its own executable directory.
                branch = self.root/manager; branch.mkdir()
                self.bin = branch
                self.env['PATH']=str(branch); self.env['MOCK_BIN']=str(branch)
                self.env['MOCK_LOG']=str(branch/'packages')
                self.write('id','printf "0\\n"\n'); self.manager(manager,sudo=False)
                result = self.run_helper('notification_ensure_qrencode')
                self.assertEqual(result.returncode,0,result.stderr)
                self.assertEqual((branch/'packages').read_text().strip(),expected)

    def rotation_command(self, fail_stop=False, fail_rotation=False, fail_start=False):
        home = self.root / 'home'
        app = home / '.local/lib/kassigner-notifications'
        app.mkdir(parents=True)
        (app / 'manage.sh').write_text(SOURCE)
        self.write('systemctl', 'printf "systemctl %s\\n" "$*" >> "$MOCK_LOG"\n'
            + ('[[ "$*" != *" stop "* ]] || exit 1\n' if fail_stop else '')
            + ('[[ "$*" != *" start "* ]] || exit 1\n' if fail_start else ''))
        self.write('python3', 'printf "python %s\\n" "$*" >> "$MOCK_LOG"\n'
            + ('[[ "$*" != *--rotate-token* ]] || exit 1\n' if fail_rotation else '')
            + 'if [[ "$*" == *--pair* ]]; then printf "%s" "$MOCK_PAIRING"; fi\n')
        self.write('qrencode', 'printf "Fixture QR rendered\\n"\n')
        env = dict(self.env, HOME=str(home), PATH=str(self.bin)+':/usr/bin:/bin')
        return subprocess.run(['/bin/bash',str(app/'manage.sh'),'rotate-token'],
            env=env,capture_output=True,text=True)

    def test_rotation_stops_only_notification_service_before_rotating_and_restarts(self):
        result = self.rotation_command()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.root/'packages').read_text().splitlines()
        self.assertEqual(calls[0], 'systemctl --user stop kassigner-notifications.service')
        self.assertTrue(calls[1].endswith('server.py --rotate-token'))
        self.assertEqual(calls[2], 'systemctl --user start kassigner-notifications.service')
        self.assertTrue(calls[3].endswith('server.py --wait-ready'))
        self.assertTrue(calls[4].endswith('server.py --pair'))
        self.assertEqual(len(calls), 5)
        self.assertIn(PAIRING, result.stdout)
        self.assertIn('Fixture QR rendered', result.stdout)

    def test_failed_stop_does_not_rotate_or_print_a_code(self):
        result = self.rotation_command(fail_stop=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('--rotate-token', (self.root/'packages').read_text())
        self.assertNotIn(PAIRING, result.stdout)

    def test_failed_rotation_restarts_service_without_printing_a_code(self):
        result = self.rotation_command(fail_rotation=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('systemctl --user start kassigner-notifications.service', (self.root/'packages').read_text())
        self.assertNotIn(PAIRING, result.stdout)

    def test_failed_restart_does_not_print_a_code(self):
        result = self.rotation_command(fail_start=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('--wait-ready', (self.root/'packages').read_text())
        self.assertNotIn(PAIRING, result.stdout)

    def test_render_failure_keeps_paste_fallback(self):
        self.write('qrencode','exit 1\n')
        result = self.run_helper('notification_show_pairing')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('QR rendering failed',result.stdout)
        self.assertIn(PAIRING,result.stdout)


if __name__ == '__main__':
    unittest.main()
