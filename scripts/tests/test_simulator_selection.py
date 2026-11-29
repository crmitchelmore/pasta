import json
from pathlib import Path
import subprocess
import sys
import unittest


SELECTOR = Path(__file__).resolve().parents[1] / 'ci-select-ios-simulator.py'


def runtime(identifier, version, *models, available=True):
    return dict(identifier=identifier, platform='iOS', version=version, isAvailable=available,
                supportedDeviceTypes=[dict(productFamily=name.split()[0], name=name, identifier=name.replace(' ', '-'))
                                      for name in models])


class SimulatorSelectionTests(unittest.TestCase):
    def select(self, *runtimes):
        return subprocess.run([sys.executable, SELECTOR], input=json.dumps(dict(runtimes=runtimes)),
                              text=True, capture_output=True)

    def test_selects_supported_pair_independent_of_runtime_order(self):
        generic = runtime('generic', '27.2', 'iPhone 17', 'iPad Pro')
        variant = runtime('device-specific', '27.2', 'iPhone Air')
        for runtimes in ((generic, variant), (variant, generic)):
            result = self.select(*runtimes)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), 'generic\tiPhone-17')

    def test_newer_phone_runtime_without_preferred_model(self):
        result = self.select(runtime('old', '26.3', 'iPhone 17'), runtime('new', '27.2', 'iPhone Air'),
                             runtime('tablet', '28.0', 'iPad Pro'), runtime('disabled', '29.0', 'iPhone 17', available=False))
        self.assertEqual(result.stdout.strip(), 'new\tiPhone-Air')

    def test_no_supported_phone_fails_before_create(self):
        result = self.select(runtime('tablet', '27.2', 'iPad Pro'))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('supported iPhone', result.stderr)
