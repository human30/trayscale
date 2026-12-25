#!/usr/bin/env python3
"""Exercise privileged installer transactions using disposable files and mocks.

The production scripts have no test mode or destination override. These tests
rewrite a temporary copy's fixed /Library paths and native macOS commands. No
launchd service, route, real privileged directory, or tailscaled is contacted.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

from install_test import MOCK, SOURCE_ROOT


LABEL = "local.trayscale.routing"
HELPER_MOCK = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ['INSTALL_TEST_LOG'], 'a') as output:
    output.write(json.dumps(['helper', args]) + '\n')
if args[:1] == ['--check-config']:
    config_path = pathlib.Path(args[1])
elif args[:1] in (['--check-uninstall'], ['--cleanup-only']) and args[1:2] == ['--config']:
    config_path = pathlib.Path(args[2])
else:
    sys.exit(2)
try:
    config = json.loads(config_path.read_text())
    assert type(config['version']) is int and config['version'] == 1
    assert type(config['allowedUID']) is int and config['allowedUID'] > 0
    assert isinstance(config['tailscaleSocket'], str) and config['tailscaleSocket'].startswith('/')
except (ValueError, KeyError, AssertionError):
    sys.exit(1)
if args[0] == '--check-uninstall' and os.environ.get('MOCK_EXIT_NODE'): sys.exit(1)
if args[0] == '--cleanup-only' and os.environ.get('MOCK_FAIL_CLEANUP'): sys.exit(1)
'''


class RouteHelperInstallerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="trayscale-helper-inst-")
        self.root = Path(self.temp.name).resolve()
        self.library = self.root / "Library"
        self.library.mkdir(mode=0o755)
        (self.library / "Application Support").mkdir(mode=0o755)
        self.helpers = self.library / "PrivilegedHelperTools"
        self.daemons = self.library / "LaunchDaemons"
        self.helpers.mkdir(mode=0o755)
        self.daemons.mkdir(mode=0o755)
        self.config_dir = self.library / "Application Support/TrayscaleRouting"
        self.config = self.config_dir / "config.json"
        self.helper = self.helpers / LABEL
        self.daemon = self.daemons / (LABEL + ".plist")
        self.log = self.root / "commands.jsonl"
        self.log.touch()
        self.launch_state = self.root / "launch-state.json"
        self.native = self.root / "native"
        self.native.mkdir()
        mock = self.native / "mock.py"
        mock.write_text(MOCK)
        mock.chmod(0o755)
        for name in ("id", "uname", "sw_vers", "codesign", "plutil", "stat", "chown", "launchctl", "mv"):
            (self.native / name).symlink_to(mock)
        self.app = self.root / "App space 'café' & $(id)/Trayscale.app"
        self.resources = self.app / "Contents/Resources"
        self.resources.mkdir(parents=True)
        self.socket = "/var/run/tailscaled.socket"
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "local.trayscale.app", "TSSocketPath": self.socket,
        }))
        self.source_helper = self.resources / "TrayscaleRouteHelper"
        self.source_helper.write_text(HELPER_MOCK)
        self.source_helper.chmod(0o755)
        # Simulate the old helper's lifetime without probing a real PID or sleeping.
        for tool, body in {
            "kill": 'n=$(cat "$MOCK_PID_PROBES" 2>/dev/null || echo 0); '
                    'echo "$((n+1))" > "$MOCK_PID_PROBES"; [ "$n" -lt "$MOCK_LIVE_PROBES" ]',
            "sleep": 'exit 0',
        }.items():
            stub = self.native / tool
            stub.write_text("#!/bin/sh\n" + body + "\n")
            stub.chmod(0o755)
        for name in ("install_route_helper.sh", "uninstall_route_helper.sh"):
            text = (SOURCE_ROOT / "script" / name).read_text()
            text = text.replace("/Library", str(self.library))
            for command in ("id", "uname", "sw_vers", "codesign", "plutil", "stat"):
                text = text.replace("/usr/bin/" + command, str(self.native / command))
            for command in ("launchctl", "mv", "kill", "sleep"):
                text = text.replace("/bin/" + command, str(self.native / command))
            text = text.replace("/usr/sbin/chown", str(self.native / "chown"))
            (self.resources / name).write_text(text)
        self.env = dict(os.environ, INSTALL_TEST_LOG=str(self.log), MOCK_UID="0",
                        MOCK_LAUNCH_STATE=str(self.launch_state))

    def tearDown(self):
        self.temp.cleanup()

    def invoke(self, *args, env=None, uninstall=False):
        script = self.resources / ("uninstall_route_helper.sh" if uninstall else "install_route_helper.sh")
        command = ["/bin/bash", str(script)]
        if not uninstall:
            command += ["--uid", "501"]
        command += list(args)
        return subprocess.run(command, capture_output=True, text=True, timeout=20,
                              env=dict(self.env, **(env or {})))

    def calls(self, name):
        return [args for tool, args in map(json.loads, self.log.read_text().splitlines()) if tool == name]

    def existing_install(self, loaded=True):
        self.config_dir.mkdir(mode=0o700)
        self.helper.write_text(HELPER_MOCK + "\n# Previous installed helper\n")
        self.helper.chmod(0o755)
        self.config.write_text(json.dumps({"version": 1, "allowedUID": 501, "tailscaleSocket": self.socket}, indent=2) + "\n")
        self.config.chmod(0o600)
        self.daemon.write_bytes(plistlib.dumps({"Label": LABEL, "ProgramArguments": [str(self.helper), "--config", str(self.config)], "TestPrevious": True}))
        self.daemon.chmod(0o644)
        (self.config_dir / "state.json").write_text('{"recovery":"preserve"}\n')
        (self.config_dir / "helper.log").write_text("previous log\n")
        (self.config_dir / "helper.log").chmod(0o600)
        self.launch_state.write_text(json.dumps({"loaded": loaded, "bootstraps": 0}))

    def assert_no_service_mutation(self):
        self.assertFalse(any(args[0] in ("bootstrap", "bootout") for args in self.calls("launchctl")))

    def test_nonroot_and_invalid_uid_fail_before_privileged_changes(self):
        result = self.invoke(env={"MOCK_UID": "501"})
        self.assertNotEqual(result.returncode, 0)
        for value in ("0", "-1", "501;id", "", "99999999999999999999"):
            with self.subTest(uid=value):
                result = self.invoke("--uid", value)
                self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.config_dir.exists())
        self.assert_no_service_mutation()

    def test_nonmac_is_rejected(self):
        result = self.invoke(env={"MOCK_OS": "Linux"})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.config_dir.exists())

    def test_new_install_uses_fixed_root_service_and_literal_paths(self):
        socket = "/var/run/socket 'quote' & $(id)"
        result = self.invoke("--socket", socket)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.config.read_text()), {"version": 1, "allowedUID": 501, "tailscaleSocket": socket})
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.helper.stat().st_mode & 0o777, 0o755)
        self.assertEqual(self.daemon.stat().st_mode & 0o777, 0o644)
        daemon = plistlib.loads(self.daemon.read_bytes())
        self.assertEqual(daemon["ProgramArguments"], [str(self.helper), "--config", str(self.config)])
        self.assertEqual(daemon["UserName"], "root")
        self.assertEqual(daemon["GroupName"], "wheel")
        self.assertEqual(daemon["ExitTimeOut"], 10)
        self.assertTrue(daemon["KeepAlive"])
        self.assertEqual([args for args in self.calls("launchctl") if args[0] == "bootstrap"], [["bootstrap", "system", str(self.daemon)]])
        self.assertEqual(self.calls("curl"), [])
        self.assertFalse((self.config_dir / "install.lock").exists())
        self.assertFalse(list(self.helpers.glob(".trayscale-routing.*")))

    def test_signature_failure_never_stops_existing_helper(self):
        self.existing_install()
        previous = self.helper.read_bytes()
        result = self.invoke(env={"MOCK_FAIL_SIGN": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.helper.read_bytes(), previous)
        self.assert_no_service_mutation()

    def test_upgrade_preserves_config_bytes_and_recovery_journal(self):
        self.existing_install()
        previous = self.config.read_bytes()
        journal = (self.config_dir / "state.json").read_bytes()
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.config.read_bytes(), previous)
        self.assertEqual((self.config_dir / "state.json").read_bytes(), journal)
        self.assertTrue(json.loads(self.launch_state.read_text())["loaded"])
        self.assertEqual([args for args in self.calls("launchctl") if args[0] == "bootout"], [["bootout", "system/" + LABEL]])

    def test_config_mismatch_does_not_stop_service_or_replace_files(self):
        self.existing_install()
        previous = self.config.read_bytes()
        result = self.invoke("--socket", "/var/run/other-tailscaled.socket")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("different socket", result.stderr)
        self.assertEqual(self.config.read_bytes(), previous)
        self.assert_no_service_mutation()

    def test_invalid_existing_config_is_preserved_without_stopping_service(self):
        self.existing_install()
        self.config.write_text('{"version": "1", "allowedUID": 501, "tailscaleSocket": "/var/run/tailscaled.socket"}')
        previous = self.config.read_bytes()
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("existing config is invalid", result.stderr)
        self.assertEqual(self.config.read_bytes(), previous)
        self.assert_no_service_mutation()

    def test_symlink_config_is_refused(self):
        self.existing_install()
        original = self.root / "original.json"
        self.config.rename(original)
        self.config.symlink_to(original)
        previous = original.read_bytes()
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(original.read_bytes(), previous)
        self.assert_no_service_mutation()

    def test_writable_privileged_parent_is_refused(self):
        self.helpers.chmod(0o777)
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.helper.exists())
        self.assert_no_service_mutation()

    def test_new_install_bootstrap_failure_rolls_back_all_installed_files(self):
        result = self.invoke(env={"MOCK_FAIL_BOOTSTRAP": "1"})
        self.assertNotEqual(result.returncode, 0)
        for path in (self.helper, self.daemon, self.config):
            self.assertFalse(path.exists(), str(path))
        self.assertFalse((self.config_dir / "install.lock").exists())

    def test_failed_upgrade_restores_files_and_restarts_old_service(self):
        self.existing_install()
        old = {path: path.read_bytes() for path in (self.helper, self.daemon, self.config)}
        result = self.invoke(env={"MOCK_FAIL_BOOTSTRAP": "1"})
        self.assertNotEqual(result.returncode, 0)
        for path, content in old.items():
            self.assertEqual(path.read_bytes(), content)
        self.assertTrue(json.loads(self.launch_state.read_text())["loaded"])
        self.assertEqual(len([args for args in self.calls("launchctl") if args[0] == "bootstrap"]), 2)

    def test_still_exiting_helper_is_not_restarted_or_replaced(self):
        self.existing_install()
        before = {p: p.read_bytes() for p in (self.helper, self.daemon, self.config)}
        probes = self.root / "pid-probes"
        result = self.invoke(env={"MOCK_HELPER_PID": "4242", "MOCK_PID_PROBES": str(probes),
                                  "MOCK_LIVE_PROBES": "99"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not exit", result.stderr)
        self.assertEqual({p: p.read_bytes() for p in before}, before)
        self.assertFalse(any(a[0] == "bootstrap" for a in self.calls("launchctl")))
        self.assertFalse(json.loads(self.launch_state.read_text())["loaded"])

    def test_exit_in_final_wait_interval_allows_upgrade(self):
        self.existing_install()
        probes = self.root / "pid-probes"
        result = self.invoke(env={"MOCK_HELPER_PID": "4242", "MOCK_PID_PROBES": str(probes),
                                  "MOCK_LIVE_PROBES": "15"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(probes.read_text().strip(), "16")
        self.assertEqual(self.helper.read_bytes(), self.source_helper.read_bytes())
        self.assertTrue(json.loads(self.launch_state.read_text())["loaded"])

    def test_install_lock_refuses_concurrent_change(self):
        self.existing_install()
        lock = self.config_dir / "install.lock"
        lock.mkdir(mode=0o700)
        previous = self.helper.read_bytes()
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.helper.read_bytes(), previous)
        self.assertTrue(lock.is_dir())
        self.assert_no_service_mutation()

    def test_uninstall_refuses_active_exit_node_before_stopping_service(self):
        self.existing_install()
        result = self.invoke(uninstall=True, env={"MOCK_EXIT_NODE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.helper.exists())
        self.assertTrue(self.config.exists())
        self.assert_no_service_mutation()

    def test_uninstall_is_safe_when_optional_helper_was_never_installed(self):
        self.helpers.rmdir()
        self.daemons.rmdir()
        result = self.invoke(uninstall=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("not installed", result.stdout)
        self.assertFalse(self.config_dir.exists())
        self.assert_no_service_mutation()

    def test_uninstall_cleanup_failure_preserves_recovery_and_executable(self):
        self.existing_install()
        journal = (self.config_dir / "state.json").read_bytes()
        result = self.invoke(uninstall=True, env={"MOCK_FAIL_CLEANUP": "1"})
        self.assertNotEqual(result.returncode, 0)
        for path in (self.helper, self.daemon, self.config):
            self.assertTrue(path.exists())
        self.assertEqual((self.config_dir / "state.json").read_bytes(), journal)
        self.assertFalse(json.loads(self.launch_state.read_text())["loaded"])

    def test_uninstall_removes_only_service_files_and_preserves_journal_and_log(self):
        self.existing_install()
        retained = {path: path.read_bytes() for path in (self.config_dir / "state.json", self.config_dir / "helper.log")}
        result = self.invoke(uninstall=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        for path in (self.helper, self.daemon, self.config):
            self.assertFalse(path.exists())
        for path, content in retained.items():
            self.assertEqual(path.read_bytes(), content)
        self.assertFalse((self.config_dir / "install.lock").exists())
        self.assertEqual([args[0] for args in self.calls("helper")], ["--check-uninstall", "--cleanup-only"])

    def test_uninstall_clears_saved_opt_in_and_keeps_other_journal_fields(self):
        self.existing_install()
        state = self.config_dir / "state.json"
        journal = {"version": 1, "enabled": True, "ownedRoutes": [], "wasManaging": False, "recoveryUntilWall": 12.5}
        state.write_text(json.dumps(journal))
        state.chmod(0o600)
        result = self.invoke(uninstall=True, env={"MOCK_FAIL_CLEANUP": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(state.read_text()), journal)
        result = self.invoke(uninstall=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(state.read_text()), dict(journal, enabled=False))
        self.assertEqual(state.stat().st_mode & 0o777, 0o600)
        self.assertFalse((self.config_dir / "install.lock").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
