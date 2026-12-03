import importlib.util
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "ios_stable_archive", Path(__file__).resolve().parents[1] / "ios-stable-archive.py"
)
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)


class IOSStableArchiveTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "macOS codesign is required")
    def test_extracts_cdhash_from_real_signed_fixture(self):
        with TemporaryDirectory() as directory:
            fixture = Path(directory) / "SignedFixture.app"
            contents = fixture / "Contents"
            executable = contents / "MacOS/signed-fixture"
            executable.parent.mkdir(parents=True)
            shutil.copyfile("/usr/bin/true", executable)
            executable.chmod(0o755)
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "com.pasta.test-fixture",
                "CFBundleExecutable": executable.name,
                "CFBundlePackageType": "APPL",
            }))
            subprocess.run(["codesign", "--force", "--sign", "-", str(fixture)], check=True, capture_output=True)
            subprocess.run(["codesign", "--verify", "--strict", str(fixture)], check=True, capture_output=True)
            self.assertRegex(archive.signed_app_cdhash(fixture), r"^[a-f0-9]{40}$")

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

    def test_signed_upload_intent_records_the_original_app_and_attempt(self):
        candidate = {"tag": "stable-candidate-4", "publicationScope": "ios-only",
                     "train": "stable", "source": "a" * 40,
                     "surfaces": {"ios": {"toolchain": "Xcode 27.2", "version": "1.10.1", "build": "1061"}}}
        options = {"method": "app-store-connect", "destination": "upload",
                   "testFlightInternalTestingOnly": False, "manageAppVersionAndBuildNumber": False,
                   "teamID": "TESTTEAM10", "provisioningProfiles": {"com.pasta.ios": "profile"}}
        environment = {"APPLE_TEAM_ID": "TESTTEAM10", "DUO_RUNTIME": "27.2", "DUO_SDK": "27.2",
                       "GITHUB_RUN_ID": "88", "GITHUB_RUN_ATTEMPT": "2"}
        with TemporaryDirectory() as directory:
            root = Path(directory)
            signed = root / "PastaIOS.xcarchive"
            manifest = root / "manifest.json"
            export = root / "ExportOptions.plist"
            receipt = root / "intent.json"
            manifest.write_text(json.dumps(candidate) + "\n")
            export.write_bytes(plistlib.dumps(options))
            with (patch.dict(archive.os.environ, environment),
                  patch.object(archive.internal_archive, "verify_archive", return_value=("27.2", {"UUID": "profile"}, b"")),
                  patch.object(archive.internal_archive, "capture") as capture):
                capture.return_value = SimpleNamespace(stderr=b"unrelated\nCDHash=" + b"e" * 40 + b"\n")
                archive.main(signed, manifest, export, receipt)
                capture.assert_called_once_with("codesign", "-dvvv", str(signed / "Products/Applications/PastaIOS.app"))
                intent = json.loads(receipt.read_text())
                self.assertEqual((intent["tag"], intent["manifestHash"], intent["signedAppCDHash"],
                                  intent["run"], intent["attempt"]),
                                 (candidate["tag"], hashlib.sha256(manifest.read_bytes()).hexdigest(), "e" * 40, 88, 2))
                self.assertNotIn("appleBuildID", intent)
                capture.return_value = SimpleNamespace(stderr=b"no code directory hash")
                with self.assertRaisesRegex(ValueError, "code directory hash"):
                    archive.main(signed, manifest, export, receipt)
