import importlib.util
from pathlib import Path
import unittest
from datetime import datetime, timedelta
from scripts.ios_sdk import verify_sdk

spec = importlib.util.spec_from_file_location(
    "internal_alpha", Path(__file__).resolve().parents[1] / "internal-ios-alpha-export.py"
)
internal_alpha = importlib.util.module_from_spec(spec)
spec.loader.exec_module(internal_alpha)


class InternalIOSAlphaExportTest(unittest.TestCase):
    def test_device_archive_matches_selected_duo_sdk(self):
        info = {"DTPlatformName": "iphoneos", "DTSDKName": "iphoneos27.2"}
        verify_sdk(info, "27.2")
        verify_sdk(dict(info, DTSDKName="iphoneos27.1"), "27.1")
        for archive, tool in [
            (info, "27.1"),
            (dict(info, DTSDKName="iphoneos27.0"), "27.0"),
            (dict(info, DTPlatformName="iphonesimulator"), "27.2"),
            (dict(info, DTSDKName="iphoneosbroken"), "27.2"),
        ]:
            with self.subTest(archive=archive, selected=tool), self.assertRaises(ValueError):
                verify_sdk(archive, tool)

    def test_export_requires_distribution_identity_and_production_profile(self):
        team = "8X4ZN58TYH"
        identity = f"Authority=Apple Distribution: test\nTeamIdentifier={team}"
        entitlements = {"application-identifier": f"{team}.com.pasta.ios",
                        "aps-environment": "production", "get-task-allow": False}
        profile = {"UUID": "acf03f36-185b-490e-92eb-bd0ab83cef60",
                   "ExpirationDate": datetime.now() + timedelta(days=1), "Entitlements": entitlements}
        internal_alpha.verify_signing(identity, entitlements, profile, team)
        for authority, signed, embedded in [
            (identity.replace("Distribution", "Development"), entitlements, profile),
            (identity, dict(entitlements, **{"get-task-allow": True}), profile),
            (identity, dict(entitlements, **{"aps-environment": "development"}), profile),
            (identity, entitlements, dict(profile, ProvisionedDevices=["test"])),
            (identity, entitlements, dict(profile, ExpirationDate=datetime(2000, 1, 1))),
        ]:
            with self.subTest(authority=authority, signed=signed, embedded=embedded), self.assertRaises(ValueError):
                internal_alpha.verify_signing(authority, signed, embedded, team)
        options = internal_alpha.export_options(profile, team)
        self.assertIs(options["testFlightInternalTestingOnly"], True)
        self.assertIs(options["manageAppVersionAndBuildNumber"], False)
        self.assertEqual(options["provisioningProfiles"], {"com.pasta.ios": profile["UUID"]})
