"""Failure injection against the real CI entrypoints; no Xcode or network needed.

The subprocess doubles replace only external executables. They deliberately
emit reassuring success text alongside failures to prove the shell cannot
turn a failed build, incomplete test run, or unverified upload into green CI.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CIGateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="pasta-gates-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = {
            **os.environ,
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "STATE_DIR": str(self.root / "state"),
            "DIAG_DIR": str(self.root / "diagnostics"),
            "RESULT_BUNDLE": str(self.root / "tests.xcresult"),
            "DERIVED_DATA": str(self.root / "derived"),
            "SIM_UDID": "fake-simulator",
            "RUNNER_TEMP": str(self.root),
            "GITHUB_STEP_SUMMARY": str(self.root / "summary.md"),
            "MOCK_RESULT": json.dumps({
                "result": "Passed", "totalTestCount": 2, "passedTests": 2,
                "failedTests": 0, "skippedTests": 0, "testFailures": [],
            }),
        }
        self.executable("xcodebuild", """
import os, sys
from pathlib import Path
if '-onlyUsePackageVersionsFromResolvedFile' not in sys.argv:
    sys.exit('The native gate must preserve strict dependency resolution')
if '-derivedDataPath' not in sys.argv or sys.argv[sys.argv.index('-derivedDataPath') + 1] != os.environ['DERIVED_DATA']:
    sys.exit('Settings, build and test must reuse the resolved package workspace')
if '-showBuildSettings' in sys.argv:
    print('Build settings for action build and target PastaSync:')
    print('    SWIFT_ACTIVE_COMPILATION_CONDITIONS = PASTA_IOS_CLOUDKIT_PROVISIONED')
    print('Build settings for action build and target PastaIOS:')
    print('    SWIFT_ACTIVE_COMPILATION_CONDITIONS = ' + os.environ.get('MOCK_APP_CONDITIONS', 'PASTA_IOS_CLOUDKIT_PROVISIONED'))
    sys.exit(0)
if '-retry-tests-on-failure' in sys.argv:
    sys.exit('Retries must not conceal a failing gate')
if '-resultBundlePath' in sys.argv:
    Path(sys.argv[sys.argv.index('-resultBundlePath') + 1]).mkdir()
if os.environ.get('MOCK_OMIT_SUCCESS') != '1':
    action = 'BUILD' if 'build-for-testing' in sys.argv else 'EXECUTE'
    print(f'** TEST {action} SUCCEEDED **')
sys.exit(int(os.environ.get('MOCK_XCODE_EXIT', '0')))
""")
        self.executable("xcrun", """
import os, sys
from pathlib import Path
if not Path(sys.argv[sys.argv.index('--path') + 1]).is_dir():
    sys.exit('Missing result bundle')
print(os.environ['MOCK_RESULT'])
sys.exit(int(os.environ.get('MOCK_RESULT_EXIT', '0')))
""")

    def executable(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env python3\n' + body)
        path.chmod(0o755)

    def run_script(self, script, *args, success, **environment):
        result = subprocess.run(
            ['bash', str(ROOT / 'scripts' / script), *args],
            cwd=self.root, env={**self.env, **environment},
            capture_output=True, text=True, timeout=15,
        )
        output = result.stdout + result.stderr
        if success:
            self.assertEqual(result.returncode, 0, output)
        else:
            self.assertNotEqual(result.returncode, 0, output)
        return output

    def test_split_simulator_boot_preserves_readiness_and_legacy_create(self):
        self.executable("defaults", "pass")
        self.executable("xcrun", """
import json, os, sys
from pathlib import Path
with (Path(os.environ['STATE_DIR']) / 'commands').open('a') as log:
    print(' '.join(sys.argv[1:]), file=log)
if sys.argv[2] == 'list':
    print(json.dumps({'runtimes': [{'platform': 'iOS', 'isAvailable': True,
        'version': '27.0', 'identifier': 'mock-runtime', 'supportedDeviceTypes': [
        {'productFamily': 'iPhone', 'name': 'iPhone 17', 'identifier': 'mock-device'}]}]}))
elif sys.argv[2] == 'create':
    print('created-id')
elif sys.argv[2] == 'bootstatus':
    sys.exit(int(os.environ.get('BOOT_EXIT', '0')))
""")
        def run(command, success=True, **env):
            self.run_script('ci-ios-e2e.sh', command, success=success, SIM_UDID='',
                            GITHUB_ENV='', GITHUB_OUTPUT='', **env)

        commands = Path(self.env['STATE_DIR']) / 'commands'
        run('start-simulator')
        self.assertEqual(commands.read_text().splitlines()[-1], 'simctl boot created-id')
        self.assertNotIn('bootstatus', commands.read_text())
        run('wait-for-simulator', success=False, BOOT_EXIT='1')
        self.assertEqual(commands.read_text().splitlines()[-1], 'simctl bootstatus created-id -b')
        run('create-simulator')
        self.assertEqual(commands.read_text().splitlines()[-2:],
                         ['simctl boot created-id', 'simctl bootstatus created-id -b'])

    def test_successful_build_and_nonempty_test_run_pass(self):
        self.run_script('ci-ios-e2e.sh', 'build-for-testing', success=True)
        output = self.run_script('ci-ios-e2e.sh', 'test', success=True)
        self.assertIn('Verified 2 passing XCUITests', output)

    def test_package_flag_cannot_hide_missing_app_release_approval(self):
        output = self.run_script('ci-ios-e2e.sh', 'build-for-testing',
                                 success=False, MOCK_APP_CONDITIONS='')
        self.assertIn('lacks PASTA_IOS_CLOUDKIT_PROVISIONED', output)

    def test_success_banner_cannot_hide_xcodebuild_failure(self):
        for command in ('build-for-testing', 'test'):
            with self.subTest(command=command):
                output = self.run_script('ci-ios-e2e.sh', command, success=False, MOCK_XCODE_EXIT='65')
                self.assertIn('xcodebuild exited 65', output)

    def test_log_write_failure_is_not_ignored(self):
        self.executable('tee', """
import sys
from pathlib import Path
content = sys.stdin.read()
Path(sys.argv[1]).write_text(content)
print(content)
sys.exit(1)
""")
        for command in ('build-for-testing', 'test'):
            with self.subTest(command=command):
                output = self.run_script('ci-ios-e2e.sh', command, success=False)
                self.assertIn('log writer exited 1', output)

    def test_zero_exit_without_expected_operation_success_fails(self):
        for command in ('build-for-testing', 'test'):
            with self.subTest(command=command):
                self.run_script('ci-ios-e2e.sh', command, success=False, MOCK_OMIT_SUCCESS='1')

    def test_unreadable_result_fails_even_with_valid_json(self):
        self.run_script('ci-ios-e2e.sh', 'test', success=False, MOCK_RESULT_EXIT='1')

    def test_incomplete_or_failed_coverage_cannot_pass(self):
        valid = json.loads(self.env['MOCK_RESULT'])
        cases = {
            'zero tests': {**valid, 'totalTestCount': 0, 'passedTests': 0},
            'skipped test': {**valid, 'passedTests': 1, 'skippedTests': 1},
            'failed test': {**valid, 'result': 'Failed', 'passedTests': 1, 'failedTests': 1},
            'inconsistent count': {**valid, 'totalTestCount': 3},
            'failure details with passing counts': {**valid, 'testFailures': [{'testName': 'journey'}]},
            'missing fields': {'result': 'Passed'},
            'noninteger count': {**valid, 'passedTests': '2'},
        }
        for name, summary in cases.items():
            with self.subTest(name=name):
                output = self.run_script('ci-ios-e2e.sh', 'test', success=False, MOCK_RESULT=json.dumps(summary))
                self.assertIn('coverage gate requires', output)

    def test_malformed_result_fails(self):
        self.run_script('ci-ios-e2e.sh', 'test', success=False, MOCK_RESULT='{')

    def prepare_asc(self):
        key = self.root / 'test-only.p8'
        subprocess.run(['openssl', 'genpkey', '-algorithm', 'EC', '-pkeyopt',
                        'ec_paramgen_curve:P-256', '-out', str(key)],
                       check=True, capture_output=True)
        self.env.update({
            'APP_STORE_CONNECT_KEY_ID': 'TESTKEY123',
            'APP_STORE_CONNECT_ISSUER_ID': '00000000-0000-0000-0000-000000000000',
            'ASC_KEY_PATH': str(key),
            'ASC_TIMEOUT_MINUTES': '0', 'ASC_POLL_SECONDS': '0',
        })
        self.executable('curl', """
import json, os, sys
url = sys.argv[-1]
if '/v1/apps?' in url:
    apps = json.loads(os.environ.get('MOCK_ASC_APPS', json.dumps([
        {'id': '456', 'attributes': {'bundleId': 'com.pasta.ios'}}
    ])))
    print(json.dumps({'data': apps}))
else:
    state = os.environ.get('MOCK_ASC_STATE', 'VALID')
    from urllib.parse import urlparse, parse_qs
    parsed = urlparse(url)
    query = parse_qs(parsed.query)
    if (parsed.path != '/v1/apps/456/buildUploads' or query['filter[platform]'] != ['IOS']
            or query['filter[cfBundleShortVersionString]'] != ['1.2.3']
            or query['filter[cfBundleVersion]'] != ['123'] or query['include'] != ['build']):
        sys.exit(1)
    if state == 'HTTP_FAILURE':
        sys.exit(22)
    attrs = {'platform': 'IOS', 'cfBundleShortVersionString': '1.2.3', 'cfBundleVersion': '123',
             'state': {'state': 'COMPLETE'}}
    upload = {'type': 'buildUploads', 'attributes': attrs,
              'relationships': {'build': {'data': {'type': 'builds', 'id': 'linked'}}}}
    row = {'id': 'linked', 'type': 'builds', 'attributes': {'version': '123', 'processingState': state}}
    if state == 'FAILED_UPLOAD':
        attrs['state'] = {'state': 'FAILED', 'errors': [{'code': 'ITMS-90000'}]}
    if state == 'WRONG_LINK':
        row['id'] = 'another-build'
        row['attributes']['processingState'] = 'VALID'
    print(json.dumps({'data': [] if state == 'NOT_FOUND' else [upload],
                      'included': [] if state == 'FAILED_UPLOAD' else [row]}))
""")

    def test_asc_confirmed_valid_build_passes(self):
        self.prepare_asc()
        self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123', success=True)

    def test_asc_matches_exact_bundle_when_alpha_is_returned_first(self):
        self.prepare_asc()
        apps = [
            {'id': 'alpha-app', 'attributes': {'bundleId': 'com.pasta.ios.alpha'}},
            {'id': '456', 'attributes': {'bundleId': 'com.pasta.ios'}},
        ]
        output = self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123',
                                 success=True, MOCK_ASC_APPS=json.dumps(apps))
        self.assertIn('app id: 456', output)

    def test_asc_missing_or_ambiguous_exact_identity_fails(self):
        self.prepare_asc()
        exact = {'id': '456', 'attributes': {'bundleId': 'com.pasta.ios'}}
        for apps in ([], [{'id': 'alpha-app', 'attributes': {'bundleId': 'com.pasta.ios.alpha'}}],
                     [exact, exact], [{'id': 'missing-attributes'}]):
            with self.subTest(apps=apps):
                output = self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123',
                                         success=False, MOCK_ASC_APPS=json.dumps(apps))
                self.assertIn('refusing to poll another app', output)
                self.assertNotIn('processed successfully', output)

    def test_failed_upload_reports_apple_error_before_build_exists(self):
        self.prepare_asc()
        output = self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123',
                                 success=False, MOCK_ASC_STATE='FAILED_UPLOAD')
        self.assertIn('Upload failed processing: ITMS-90000', output)
        self.assertNotIn('Could not verify', output)

    def test_asc_rejected_build_fails(self):
        self.prepare_asc()
        for state in ('INVALID', 'FAILED', 'UNKNOWN'):
            with self.subTest(state=state):
                output = self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123',
                                         success=False, MOCK_ASC_STATE=state)
                self.assertIn('Linked build unavailable: ' + state, output)

    def test_asc_unverified_build_or_api_failure_cannot_pass_on_timeout(self):
        self.prepare_asc()
        for state in ('PROCESSING', 'NOT_FOUND', 'WRONG_LINK', 'HTTP_FAILURE'):
            with self.subTest(state=state):
                output = self.run_script('ci-asc-wait-for-build.sh', '1.2.3', '123',
                                         success=False, MOCK_ASC_STATE=state)
                self.assertIn('Could not verify App Store Connect acceptance', output)
                self.assertIn('Do not re-upload', output)


if __name__ == '__main__':
    unittest.main()


class LaunchSmokeTests(unittest.TestCase):
    """scripts/ci-launch-smoke.sh against a stand-in app bundle.

    The stand-in is a Python script in Contents/MacOS that behaves like the
    real app's PASTA_CI contract: it prints PASTA_CI_READY, or PASTA_CI_DEGRADED,
    and exits 0 on SIGTERM. PlistBuddy/codesign/log are absent on Linux; the
    script tolerates that, so these run in the ubuntu contract job too.
    """

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="pasta-smoke-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def make_app(self, body):
        app = self.root / "Pasta.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        (app / "Contents" / "Info.plist").write_text(
            '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
            '<key>CFBundleExecutable</key><string>PastaApp</string>'
            '<key>CFBundleShortVersionString</key><string>0.0.0</string>'
            '<key>CFBundleVersion</key><string>1</string></dict></plist>'
        )
        binary = app / "Contents" / "MacOS" / "PastaApp"
        binary.write_text("#!/usr/bin/env python3\nimport os, signal, sys, time\n" + body)
        binary.chmod(0o755)
        return app

    def run_smoke(self, app, **environment):
        result = subprocess.run(
            ['bash', str(ROOT / 'scripts' / 'ci-launch-smoke.sh'), str(app)],
            cwd=self.root,
            env={**os.environ, "SMOKE_TMP": str(self.root / "smoke"), "READY_TIMEOUT": "8", "QUIT_TIMEOUT": "5", **environment},
            capture_output=True, text=True, timeout=60,
        )
        return result.returncode, result.stdout + result.stderr

    def test_ready_then_clean_sigterm_exit_passes(self):
        app = self.make_app("""
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
assert os.environ.get('PASTA_CI') == '1', 'harness must set PASTA_CI'
sys.stderr.write('PASTA_CI_READY entries=0\\n'); sys.stderr.flush()
while True: time.sleep(0.2)
""")
        code, output = self.run_smoke(app)
        self.assertEqual(code, 0, output)
        self.assertIn("Smoke test PASSED", output)

    def test_degraded_readiness_fails_fast_with_the_reason(self):
        app = self.make_app("""
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
sys.stderr.write('PASTA_CI_DEGRADED reason=in-memory-database\\n'); sys.stderr.flush()
while True: time.sleep(0.2)
""")
        started = time.monotonic()
        code, output = self.run_smoke(app, READY_TIMEOUT="30")
        elapsed = time.monotonic() - started
        self.assertNotEqual(code, 0, output)
        self.assertIn("PASTA_CI_DEGRADED reason=in-memory-database", output)
        self.assertIn("refused readiness", output)
        self.assertLess(elapsed, 20, f"degraded state must fail fast, not wait out READY_TIMEOUT ({elapsed:.1f}s)")

    def test_never_ready_still_times_out_with_the_generic_message(self):
        app = self.make_app("""
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
while True: time.sleep(0.2)
""")
        code, output = self.run_smoke(app, READY_TIMEOUT="3")
        self.assertNotEqual(code, 0, output)
        self.assertIn("never reported PASTA_CI_READY", output)


class StaplerRetryTests(unittest.TestCase):
    """scripts/ci-stapler.sh retries stapler a bounded number of times."""

    def run_stapler(self, failures):
        with tempfile.TemporaryDirectory(prefix="pasta-stapler-") as temp:
            root = Path(temp)
            counter = root / "calls"
            fake = root / "stapler"
            fake.write_text(
                "#!/bin/bash\n"
                f"n=$(( $(cat '{counter}' 2>/dev/null || echo 0) + 1 )); echo $n > '{counter}'\n"
                f"[ $n -gt {failures} ] || exit 68\n"
            )
            fake.chmod(0o755)
            result = subprocess.run(
                ['bash', str(ROOT / 'scripts' / 'ci-stapler.sh'), 'validate', 'Pasta.dmg'],
                env={**os.environ, "STAPLER_BIN": str(fake), "STAPLER_ATTEMPTS": "3", "STAPLER_RETRY_DELAY": "0"},
                capture_output=True, text=True, timeout=30,
            )
            return result.returncode, int(counter.read_text()), result.stdout + result.stderr

    def test_transient_failure_is_retried(self):
        code, calls, output = self.run_stapler(failures=2)
        self.assertEqual((code, calls), (0, 3), output)

    def test_persistent_failure_fails_with_stapler_status(self):
        code, calls, output = self.run_stapler(failures=99)
        self.assertEqual((code, calls), (68, 3), output)
        self.assertIn("after 3 attempts", output)
