"""Exercise the installed watcher flow with isolated fake macOS commands."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class WatcherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="hotspot-watcher-", dir=ROOT)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.runtime = self.root / "runtime"
        self.etc = self.root / "etc"
        self.runtime.mkdir()
        self.etc.mkdir()
        (self.etc / "secret").write_text("test-password\n")
        (self.etc / "config.template.json").write_text((ROOT / "mac/config.json").read_text())
        (self.root / "dns").write_text("9.9.9.9\n")
        self.env = dict(os.environ, MOCK_ROOT=str(self.root), VERIFIED="1", EGRESS="1", ROUTED="1")
        mock = self.root / "mock.sh"
        mock.write_text('''#!/bin/bash
command=$1; shift
case "$command" in
  launchctl)
    case "$1" in
      print) [ -f "$MOCK_ROOT/running" ] && [[ "$2" == *singbox* ]] ;;
      bootstrap) touch "$MOCK_ROOT/running" ;;
      bootout) rm -f "$MOCK_ROOT/running" ;;
      *) exit 0 ;;
    esac ;;
  route) if [ "$ROUTED" = 1 ]; then echo 'interface: utun199'; else echo 'interface: en0'; fi ;;
  pfctl) [ "$1" = -E ] && echo 'Token : 123'; exit 0 ;;
  networksetup)
    case "$1" in
      -listallhardwareports) printf 'Hardware Port: Wi-Fi\\nDevice: en0\\n' ;;
      -getdnsservers) cat "$MOCK_ROOT/dns" ;;
      -setdnsservers) printf '%s\\n' "${@:3}" > "$MOCK_ROOT/dns" ;;
    esac ;;
  sleep|logger) exit 0 ;;
esac
''')
        mock.chmod(0o755)
        source = (ROOT / "mac/hotspot-tun.sh").read_text()
        source = source.replace('. /usr/local/libexec/hotspot-lib.sh', '''
SECRET="$MOCK_ROOT/etc/secret"
PORT=8080
wifi_dev() { echo en0; }
find_proxy() { [ "$VERIFIED" = 1 ] && echo 172.20.10.1; }
egress_ok() { [ "$EGRESS" = 1 ]; }
''')
        source = source.replace('/usr/local/etc/hotspot-tun', str(self.etc))
        source = source.replace('/usr/local/var/hotspot-tun', str(self.runtime))
        source = source.replace('/var/run/hotspot-tun.json', str(self.root / 'status.json'))
        for path, name in [('/bin/launchctl', 'launchctl'), ('/sbin/route', 'route'),
                           ('/sbin/pfctl', 'pfctl'), ('/usr/sbin/networksetup', 'networksetup'),
                           ('/bin/sleep', 'sleep'), ('/usr/bin/logger', 'logger')]:
            source = source.replace(path, f'{mock} {name}')
        self.script = self.root / 'watch.sh'
        self.script.write_text(source)

    def run_watcher(self, **env):
        result = subprocess.run(['bash', str(self.script)], env=dict(self.env, **env), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads((self.root / 'status.json').read_text())

    def test_verified_proxy_enables_tun_and_restores_dns_on_leave(self):
        self.assertEqual(self.run_watcher()['state'], 'proxied')
        self.assertEqual((self.root / 'dns').read_text(), '1.1.1.1\n')
        self.assertTrue((self.root / 'running').exists())
        self.assertEqual(self.run_watcher(VERIFIED='0')['state'], 'off')
        self.assertEqual((self.root / 'dns').read_text(), '9.9.9.9\n')
        self.assertFalse((self.root / 'running').exists())

    def test_egress_failure_blocks_without_starting_tun(self):
        self.assertEqual(self.run_watcher(EGRESS='0')['state'], 'upstream-failed')
        self.assertFalse((self.root / 'running').exists())
        self.assertTrue((self.runtime / 'pf-token').exists())

    def test_route_failure_is_recorded_and_suppresses_retry(self):
        self.assertEqual(self.run_watcher(ROUTED='0')['state'], 'route-failed')
        self.assertEqual((self.runtime / 'failed-host').read_text().strip(), '172.20.10.1')
        self.assertEqual(self.run_watcher(ROUTED='1')['state'], 'route-failed')
        self.assertFalse((self.root / 'running').exists())

    def test_unverified_hotspot_remains_off(self):
        self.assertEqual(self.run_watcher(VERIFIED='0')['state'], 'off')
        self.assertFalse((self.root / 'running').exists())
        self.assertEqual((self.root / 'dns').read_text(), '9.9.9.9\n')


if __name__ == '__main__':
    unittest.main()
