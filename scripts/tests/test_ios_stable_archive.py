import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location(
    "ios_stable_archive", Path(__file__).resolve().parents[1] / "ios-stable-archive.py"
)
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)


class IOSStableArchiveTest(unittest.TestCase):
    def test_only_scoped_native_store_export_can_supply_archive_evidence(self):
        candidate = {"publicationScope": "ios-only", "train": "stable",
                     "surfaces": {"ios": {"toolchain": "Xcode 27.2"}}}
        options = {"method": "app-store-connect", "destination": "upload",
                   "testFlightInternalTestingOnly": False, "manageAppVersionAndBuildNumber": False}
        archive.verify_candidate(candidate, "27.2", "27.2", options)
        for invalid in (
            (dict(candidate, train="alpha"), "27.2", "27.2", options),
            (dict(candidate, surfaces=dict(candidate["surfaces"], mac={})), "27.2", "27.2", options),
            (candidate, "27.0", "27.2", options),
            (candidate, "27.2", "27.1", options),
            (candidate, "27.2", "27.2", dict(options, testFlightInternalTestingOnly=True)),
            (candidate, "27.2", "27.2", dict(options, manageAppVersionAndBuildNumber=True)),
        ):
            with self.subTest(candidate=invalid), self.assertRaises(ValueError):
                archive.verify_candidate(*invalid)
