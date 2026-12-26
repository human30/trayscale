#!/usr/bin/env python3
"""Portable installer flow tests; these do not compile Swift or emulate AppKit.

The production installer has no test bypass. Each test creates a disposable copy
and substitutes that copy's native macOS commands and socket-type check with
local mocks. No sockets are opened; the real network/API needs macOS testing.
No system HOME/PATH variables or real user apps/login items are changed.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest


SOURCE_ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "local.trayscale.app"

MOCK = r'''#!/usr/bin/env python3
import json, os, pathlib, plistlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['INSTALL_TEST_LOG'], 'a') as output:
    output.write(json.dumps([name, args]) + '\n')
def fail(): sys.exit(1)
if name == 'id':
    if args[:1] == ['-nu']:
        if args[1] != os.environ.get('MOCK_ALLOWED_UID', '501'): fail()
        print('test-user')
    elif len(args) == 2:
        if args[1] != 'test-user': fail()
        print(os.environ.get('MOCK_ALLOWED_UID', '501'))
    else:
        print(os.environ.get('MOCK_UID', '501'))
elif name == 'uname':
    print(os.environ.get('MOCK_OS', 'Darwin') if args == ['-s'] else 'arm64')
elif name == 'sw_vers':
    print('13.6.9')
elif name == 'xcrun':
    if '--version' in args:
        print('Apple Swift version 6.0.3 (swiftlang-test)')
    elif '--show-sdk-path' in args:
        print('/mock/MacOSX.sdk')
    else:
        if os.environ.get('MOCK_FAIL_COMPILE'): fail()
        pathlib.Path(args[args.index('-o') + 1]).write_text('new-binary')
elif name == 'curl':
    sock = args[args.index('--unix-socket') + 1]
    if sock == os.environ.get('MOCK_BAD_SOCKET'): fail()
    dest = args[args.index('-o') + 1]
    if dest != '/dev/null':
        pathlib.Path(dest).write_text('{"BackendState":"Running"}')
elif name == 'codesign':
    if os.environ.get('MOCK_FAIL_SIGN'): fail()
elif name == 'osascript':
    sys.stdin.read()
    if args[-1] == 'count': print(os.environ.get('MOCK_RUNNING', '0'))
    elif args[-1] == 'stop':
        if os.environ.get('MOCK_FAIL_STOP'): fail()
        print(os.environ.get('MOCK_RUNNING', '0'))
elif name == 'launchctl':
    state_path = os.environ.get('MOCK_LAUNCH_STATE')
    if state_path:
        state_file = pathlib.Path(state_path)
        state = json.loads(state_file.read_text()) if state_file.exists() else {'loaded': False, 'bootstraps': 0}
        if args[0] == 'print':
            if not state['loaded']: fail()
            print('pid = ' + os.environ.get('MOCK_HELPER_PID', '0'))
        elif args[0] == 'bootout':
            if os.environ.get('MOCK_FAIL_BOOTOUT'): fail()
            state['loaded'] = False
            state_file.write_text(json.dumps(state))
        elif args[0] == 'bootstrap':
            state['bootstraps'] += 1
            if os.environ.get('MOCK_FAIL_BOOTSTRAP') and state['bootstraps'] == 1:
                state_file.write_text(json.dumps(state))
                fail()
            state['loaded'] = True
            state_file.write_text(json.dumps(state))
    elif args[0] == 'print' and not os.environ.get('MOCK_AGENT_LOADED'): fail()
elif name == 'mv':
    if args[:1] == ['-f']: args = args[1:]
    if os.environ.get('MOCK_FAIL_PUBLISH') and '.trayscale-stage.' in args[0] and args[0].endswith('Trayscale.app'): fail()
    shutil.move(args[0], args[1])
elif name == 'chown':
    pass
elif name == 'stat':
    path = pathlib.Path(args[-1])
    st = path.stat()
    if args[1] == '%u': print(501 if str(path) == os.environ.get('MOCK_UNSAFE_OWNER') else 0)
    elif args[1] == '%Lp': print(oct(st.st_mode & 0o7777)[2:])
    elif args[1] == '%l': print(st.st_nlink)
    else: fail()
elif name == 'open':
    if os.environ.get('MOCK_FAIL_OPEN'): fail()
elif name == 'plutil':
    try:
        path = pathlib.Path(args[-1])
        def load():
            raw = path.read_bytes()
            try: return plistlib.loads(raw)
            except Exception: return json.loads(raw)
        if args[0] == '-create':
            path.write_bytes(plistlib.dumps({}))
        elif args[0] == '-lint':
            load()
        elif args[0] == '-insert':
            data = load()
            key, kind = args[1:3]
            if kind == '-array': value = []
            elif kind == '-bool': value = args[3] == 'true'
            elif kind == '-integer': value = int(args[3])
            else: value = args[3]
            if '.' in key:
                parent, index = key.rsplit('.', 1)
                data[parent].insert(int(index), value)
            else: data[key] = value
            path.write_bytes(plistlib.dumps(data))
        elif args[0] == '-extract':
            value = load()
            for part in args[1].split('.'):
                value = value[int(part)] if isinstance(value, list) else value[part]
            dest = args[args.index('-o') + 1]
            if dest == '-': print(str(value).lower() if isinstance(value, bool) else value)
            elif dest != '/dev/null': pathlib.Path(dest).write_text(str(value))
        elif args[0] == '-replace' and args[2] == '-bool':
            data = load()
            data[args[1]] = args[3] == 'true'
            path.write_text(json.dumps(data))
        elif args[0] == '-convert' and args[1] == 'json':
            path.write_text(json.dumps(load()))
        else: fail()
    except Exception:
        fail()
else:
    raise RuntimeError('Unhandled mock: ' + name)
'''


class InstallerTest(unittest.TestCase):
    def setUp(self):
        # Keep fixture socket paths within Darwin's 104-byte sun_path even
        # when the runner supplies a deeply nested TMPDIR.
        self.temp = tempfile.TemporaryDirectory(prefix="tst-inst-", dir="/tmp")
        self.root = Path(self.temp.name).resolve()
        self.project = self.root / "project space 'café' & literal-$(id)"
        self.project.mkdir()
        self.user_dir = self.root / "test-user"
        self.user_dir.mkdir()
        self.native = self.root / "native"
        self.native.mkdir()
        self.log = self.root / "commands.jsonl"
        self.log.touch()
        mock_main = self.native / "mock.py"
        mock_main.write_text(MOCK)
        mock_main.chmod(0o755)
        text = (SOURCE_ROOT / "install.sh").read_text()
        for name in ("id", "uname", "sw_vers", "xcrun", "curl", "codesign", "osascript", "open", "plutil"):
            (self.native / name).symlink_to(mock_main)
            text = text.replace("/usr/bin/" + name, str(self.native / name))
        (self.native / "launchctl").symlink_to(mock_main)
        text = text.replace("/bin/launchctl", str(self.native / "launchctl"))
        (self.native / "mv").symlink_to(mock_main)
        text = text.replace("/bin/mv", str(self.native / "mv"))
        text = text.replace("$HOME", str(self.user_dir))
        self.bad_socket = self.root / "bad.sock"
        self.good_socket = self.root / "good.sock"
        for path in (self.bad_socket, self.good_socket):
            path.touch()
        text = text.replace('[ -S "$candidate" ]', '[ -f "$candidate" ]')
        text = text.replace("/var/run/tailscaled.socket", str(self.bad_socket))
        text = text.replace("/opt/homebrew/var/run/tailscaled.socket", str(self.good_socket))
        # Replace the source literal containing all candidates as well: replacing
        # the first suffix above can otherwise leave the longer path prefixed.
        text = text.replace("/opt/homebrew" + str(self.bad_socket), str(self.good_socket))
        text = text.replace("/usr/local" + str(self.bad_socket), str(self.root / "missing.sock"))
        self.installer = self.project / "install.sh"
        self.installer.write_text(text)
        self.installer.chmod(0o755)
        for name in ("Trayscale.swift", "TrayscaleCore.swift", "FileDrawer.swift", "RoutePolicy.swift", "RouteHelperProtocol.swift", "RouteHelperClient.swift", "TrayscaleRouteHelper.swift"):
            (self.project / name).write_text("// mock compiler fixture\n")
        (self.project / "script").mkdir()
        for name in ("install_route_helper.sh", "uninstall_route_helper.sh"):
            (self.project / "script" / name).write_text((SOURCE_ROOT / "script" / name).read_text())
        self.cli = self.root / "tailscale 'quote' & $(id)"
        self.cli.write_text("#!/bin/sh\nexit 0\n")
        self.cli.chmod(0o755)
        self.app_parent = self.root / "Applications space 'üser' & $(id)"
        self.app_parent.mkdir()
        self.app = self.app_parent / "Trayscale.app"
        self.agent = self.user_dir / "Library/LaunchAgents" / (BUNDLE_ID + ".plist")
        self.env = dict(os.environ, INSTALL_TEST_LOG=str(self.log), MOCK_BAD_SOCKET=str(self.bad_socket))

    def tearDown(self):
        self.temp.cleanup()

    def invoke(self, *args, env=None, base=True):
        command = ["/bin/bash", str(self.installer)]
        if base:
            command += ["--app-dir", str(self.app_parent), "--tailscale", str(self.cli), "--socket", str(self.good_socket)]
        command += list(args)
        return subprocess.run(command, env=dict(self.env, **(env or {})), capture_output=True, text=True, timeout=15)

    def calls(self, name):
        return [args for tool, args in map(json.loads, self.log.read_text().splitlines()) if tool == name]

    def existing_app(self):
        contents = self.app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "MacOS/Trayscale").write_text("old-binary")
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": BUNDLE_ID}))

    def existing_agent(self):
        self.agent.parent.mkdir(parents=True)
        self.agent.write_bytes(plistlib.dumps({"Label": BUNDLE_ID, "RunAtLoad": True, "ProgramArguments": ["/usr/bin/open", "-g", str(self.app)], "TestPrevious": True}))

    def test_sign_failure_does_not_stop_or_replace_old_app(self):
        self.existing_app()
        result = self.invoke("--no-launch", env={"MOCK_FAIL_SIGN": "1", "MOCK_RUNNING": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.app / "Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertEqual(self.calls("osascript"), [])
        self.assertEqual(self.calls("open"), [])
        self.assertFalse(list(self.app_parent.glob(".trayscale-stage.*")))

    def test_paths_are_literal_and_compile_contract_is_pinned(self):
        result = self.invoke("--no-launch")
        self.assertEqual(result.returncode, 0, result.stderr)
        info = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["TSTailscaleBinary"], str(self.cli))
        self.assertEqual(info["TSSocketPath"], str(self.good_socket))
        self.assertEqual(info["CFBundleIdentifier"], BUNDLE_ID)
        self.assertEqual(info["CFBundleShortVersionString"], "3.2.0")
        self.assertEqual(info["CFBundleVersion"], "3.2.0")
        self.assertEqual(info["LSMinimumSystemVersion"], "13.0")
        self.assertTrue(info["LSUIElement"])
        compile_args = next(args for args in self.calls("xcrun") if "-o" in args)
        self.assertIn("arm64-apple-macosx13.0", compile_args)
        self.assertIn("-parse-as-library", compile_args)
        self.assertEqual(compile_args[compile_args.index("-swift-version") + 1], "5")
        self.assertIn(str(self.project / "TrayscaleCore.swift"), compile_args)
        self.assertTrue(all(args[0] == "--disable" for args in self.calls("curl")))
        self.assertFalse(self.agent.exists())

    def test_routing_helper_is_bundled_and_signed_without_privileged_installation(self):
        result = self.invoke("--no-launch")
        self.assertEqual(result.returncode, 0, result.stderr)
        resources = self.app / "Contents/Resources"
        for name in ("TrayscaleRouteHelper", "install_route_helper.sh", "uninstall_route_helper.sh"):
            self.assertTrue((resources / name).is_file(), name)
            self.assertTrue(os.access(resources / name, os.X_OK), name)
        compiles = [args for args in self.calls("xcrun") if "-o" in args]
        self.assertEqual(len(compiles), 2)
        self.assertIn(str(self.project / "RouteHelperClient.swift"), compiles[0])
        self.assertIn(str(self.project / "FileDrawer.swift"), compiles[0])
        self.assertIn(str(self.project / "RoutePolicy.swift"), compiles[1])
        self.assertIn(str(self.project / "TrayscaleRouteHelper.swift"), compiles[1])
        verifications = [args[-1] for args in self.calls("codesign") if "--verify" in args]
        self.assertEqual(len(verifications), 2)
        self.assertTrue(verifications[0].endswith("Contents/Resources/TrayscaleRouteHelper"))
        self.assertEqual(self.calls("launchctl"), [])

    def test_warns_only_for_identified_legacy_app_or_agent(self):
        legacy_id = "local.tailscaletray.app"
        info = self.app_parent / "TailscaleTray.app/Contents/Info.plist"
        agent = self.agent.with_name(legacy_id + ".plist")
        info.parent.mkdir(parents=True)
        agent.parent.mkdir(parents=True)
        for app_id, label, warn in [
            (legacy_id, None, True), (None, legacy_id, True),
            (legacy_id, legacy_id, True), ("other.app", "other.agent", False),
        ]:
            with self.subTest(app_id=app_id, label=label):
                for path, key, value in [(info, "CFBundleIdentifier", app_id), (agent, "Label", label)]:
                    if value is None:
                        path.unlink(missing_ok=True)
                    else:
                        path.write_bytes(plistlib.dumps({key: value}))
                result = self.invoke("--no-launch")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual("legacy TailscaleTray" in result.stderr, warn)
                if warn:
                    self.assertIn("Warning:", result.stderr)
                    self.assertIn("Taildrop inbox", result.stderr)

    def test_update_backs_up_and_preserves_login_without_auto_launch(self):
        self.existing_app()
        self.existing_agent()
        result = self.invoke("--no-launch", env={"MOCK_RUNNING": "1", "MOCK_AGENT_LOADED": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        backups = list(self.app_parent.glob("Trayscale.backup.*"))
        self.assertEqual(len(backups), 1)
        self.assertEqual((backups[0] / "Trayscale.app/Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertTrue(plistlib.loads((backups[0] / "login-agent.plist").read_bytes())["TestPrevious"])
        agent = plistlib.loads(self.agent.read_bytes())
        self.assertTrue(agent["RunAtLoad"])
        self.assertFalse(agent["KeepAlive"])
        self.assertEqual(agent["ProgramArguments"][2], str(self.app))
        self.assertTrue(any(args[0] == "bootout" for args in self.calls("launchctl")))
        self.assertFalse(any(args[0] == "bootstrap" for args in self.calls("launchctl")))
        self.assertTrue(any(args[-1] == "stop" for args in self.calls("osascript")))
        self.assertEqual(self.calls("open"), [])

    def test_explicit_login_is_next_login_only(self):
        result = self.invoke("--login", "--no-launch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(plistlib.loads(self.agent.read_bytes())["RunAtLoad"])
        self.assertEqual(self.calls("launchctl"), [])
        self.assertEqual(self.calls("open"), [])

    def test_explicit_no_login_removes_own_entry_and_keeps_backup(self):
        self.existing_agent()
        result = self.invoke("--no-login", "--no-launch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.agent.exists())
        self.assertEqual(len(list(self.app_parent.glob("Trayscale.backup.*/login-agent.plist"))), 1)

    def test_default_launch_is_once_without_login_enrollment(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("open"), [["-g", str(self.app)]])
        self.assertFalse(self.agent.exists())

    def test_launch_failure_rolls_back_existing_app_and_agent(self):
        self.existing_app()
        self.existing_agent()
        old_plist = self.agent.read_bytes()
        result = self.invoke(env={"MOCK_FAIL_OPEN": "1", "MOCK_AGENT_LOADED": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.app / "Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertEqual(self.agent.read_bytes(), old_plist)
        self.assertTrue(any(args[0] == "bootstrap" for args in self.calls("launchctl")))
        self.assertNotIn("Installed:", result.stdout)

    def test_cli_directory_is_rejected_before_replacement(self):
        result = self.invoke("--tailscale", str(self.native), "--no-launch")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.app.exists())
        self.assertEqual(self.calls("osascript"), [])

    def test_socket_length_is_measured_in_bytes_even_in_build_mode(self):
        result = self.invoke("--build-only", "--socket", "/" + "é" * 52, base=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.project / "dist/Trayscale.app").exists())
        self.assertEqual(self.calls("osascript"), [])

    def test_build_only_skips_daemon_and_launch(self):
        missing_cli = self.root / "not-installed/tailscale"
        missing_socket = self.root / "not-installed/tailscaled.sock"
        result = self.invoke("--build-only", "--tailscale", str(missing_cli), "--socket", str(missing_socket), base=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = self.project / "dist/Trayscale.app"
        info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["TSTailscaleBinary"], str(missing_cli))
        self.assertEqual(info["TSSocketPath"], str(missing_socket))
        self.assertEqual(self.calls("curl"), [])
        self.assertEqual([args[-1] for args in self.calls("osascript")], ["count"])
        self.assertEqual(self.calls("open"), [])

    def test_build_only_refuses_to_replace_running_dist_app(self):
        self.app = self.project / "dist/Trayscale.app"
        self.existing_app()
        result = self.invoke("--build-only", "--tailscale", str(self.cli), base=False, env={"MOCK_RUNNING": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.app / "Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertEqual([args[-1] for args in self.calls("osascript")], ["count"])
        self.assertEqual(self.calls("open"), [])
        # The signed build may enter a private staging directory. The running
        # app must never be either operand of a move.
        moves = self.calls("mv")
        self.assertEqual(len(moves), 1)
        self.assertIn(".trayscale-stage.", moves[0][-1])
        self.assertNotIn(str(self.app), moves[0])
        self.assertFalse(list(self.app.parent.glob(".trayscale-stage.*")))

    def test_fallback_ignores_unusable_first_socket(self):
        result = self.invoke("--app-dir", str(self.app_parent), "--tailscale", str(self.cli), "--no-launch", base=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        info = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["TSSocketPath"], str(self.good_socket))
        checked = [args[args.index("--unix-socket") + 1] for args in self.calls("curl")]
        self.assertEqual(checked[:2], [str(self.bad_socket), str(self.good_socket)])

    def test_root_is_rejected_before_build(self):
        result = self.invoke(env={"MOCK_UID": "0"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sudo/root", result.stderr)
        self.assertEqual(self.calls("xcrun"), [])

    def test_stop_failure_preserves_installed_app(self):
        self.existing_app()
        self.existing_agent()
        previous_agent = self.agent.read_bytes()
        result = self.invoke("--no-launch", env={"MOCK_RUNNING": "1", "MOCK_FAIL_STOP": "1", "MOCK_AGENT_LOADED": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.app / "Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertEqual(self.agent.read_bytes(), previous_agent)
        self.assertEqual(self.calls("launchctl"), [])
        self.assertEqual(self.calls("open"), [])

    def test_publish_failure_restores_app_and_loaded_login_job(self):
        self.existing_app()
        self.existing_agent()
        previous_agent = self.agent.read_bytes()
        result = self.invoke("--no-launch", env={"MOCK_RUNNING": "1", "MOCK_AGENT_LOADED": "1", "MOCK_FAIL_PUBLISH": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.app / "Contents/MacOS/Trayscale").read_text(), "old-binary")
        self.assertEqual(self.agent.read_bytes(), previous_agent)
        actions = [args[0] for args in self.calls("launchctl")]
        self.assertEqual(actions, ["print", "bootout", "bootstrap"])
        self.assertEqual(self.calls("open"), [["-g", str(self.app)]])

    def test_local_mode_does_not_change_permanent_login_entry(self):
        self.existing_agent()
        old = self.agent.read_bytes()
        result = self.invoke("--local", "--no-launch", "--tailscale", str(self.cli), "--socket", str(self.good_socket), base=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.agent.read_bytes(), old)
        self.assertEqual(self.calls("launchctl"), [])
        self.assertTrue((self.project / "dist/Trayscale.app").is_dir())


if __name__ == "__main__":
    unittest.main(verbosity=2)
