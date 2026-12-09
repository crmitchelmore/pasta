#!/usr/bin/env python3
"""Verify the signed archive and write ephemeral internal-only export options."""

import json
import os
import plistlib
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path


def sdk_version(value):
    if not isinstance(value, str) or not re.fullmatch(r"\d+(?:\.\d+){1,2}", value):
        raise ValueError("Missing or invalid iOS SDK version")
    return tuple(int(component) for component in value.split("."))


def verify_sdk(info, selected_sdk):
    archive_sdk = info.get("DTSDKName", "")
    if (info.get("DTPlatformName") != "iphoneos" or not archive_sdk.startswith("iphoneos")
            or sdk_version(archive_sdk.removeprefix("iphoneos")) < (27, 1)
            or sdk_version(archive_sdk.removeprefix("iphoneos")) != sdk_version(selected_sdk)):
        raise ValueError("The signed device archive and selected toolchain must use the same iOS SDK, version 27.1 or later")


def verify_signing(identity, entitlements, profile, team):
    if (f"TeamIdentifier={team}" not in identity.splitlines()
            or not any(line.startswith("Authority=Apple Distribution:") for line in identity.splitlines())):
        raise ValueError("Archive is not signed by the expected Apple Distribution team")
    bundle = f"{team}.com.pasta.ios"
    profile_entitlements = profile["Entitlements"]
    if (entitlements.get("application-identifier") != bundle
            or entitlements.get("aps-environment") != "production"
            or entitlements.get("get-task-allow") is not False
            or profile_entitlements.get("application-identifier") != bundle
            or profile_entitlements.get("get-task-allow") is not False
            or "ProvisionedDevices" in profile or profile.get("ProvisionsAllDevices")
            or profile["ExpirationDate"].replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc)
            or not re.fullmatch(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", profile["UUID"])):
        raise ValueError("Expected the current App Store profile and production app entitlements")


def export_options(profile, team):
    with Path("PastaIOS/ExportOptions.plist").open("rb") as stream:
        options = plistlib.load(stream)
    options.update(method="app-store-connect", destination="upload", signingStyle="manual",
                   signingCertificate="Apple Distribution", teamID=team,
                   provisioningProfiles={"com.pasta.ios": profile["UUID"]},
                   testFlightInternalTestingOnly=True, manageAppVersionAndBuildNumber=False)
    return options


def capture(*command):
    return subprocess.run(command, check=True, capture_output=True)


def verify_archive(archive, manifest_path, team):
    app = archive / "Products/Applications/PastaIOS.app"
    info = plistlib.loads((app / "Info.plist").read_bytes())
    selected_sdk = capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version").stdout.decode().strip()
    verify_sdk(info, selected_sdk)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    identity = capture("codesign", "-dvv", str(app)).stderr.decode()
    entitlements = capture("codesign", "-d", "--entitlements", ":-", str(app)).stdout
    profile = plistlib.loads(capture("security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")).stdout)
    verify_signing(identity, plistlib.loads(entitlements), profile, team)
    subprocess.run([sys.executable, "scripts/verify-release-train-archive.py", str(app), str(manifest_path), "ios"], check=True)
    return selected_sdk, profile, entitlements


def main(archive, manifest_path, destination, team):
    manifest = json.loads(manifest_path.read_text())
    ios = manifest["surfaces"]["ios"]
    if (manifest["train"] != "alpha" or manifest.get("distribution") != "internal-testflight-only"
            or not re.fullmatch(r"[a-f0-9]{40}", manifest["source"])
            or not re.fullmatch(r"[0-9A-Z]{10}", team)
            or not re.fullmatch(r"\d+\.\d+\.\d+", ios["version"])
            or not re.fullmatch(r"[1-9]\d{0,3}(?:\.\d{1,2}){0,2}", ios["build"])):
        raise ValueError("Expected an approved internal-only iOS Alpha manifest")
    _, profile, entitlements = verify_archive(archive, manifest_path, team)
    destination.mkdir(exist_ok=False, mode=0o700)
    entitlements_path = destination / "entitlements.plist"
    entitlements_path.write_bytes(entitlements)
    subprocess.run([sys.executable, "scripts/ci-verify-cloudkit-entitlements.py", str(entitlements_path)], check=True,
                   env=os.environ | {"ICLOUD_CONTAINER": "iCloud.com.pasta.ios"})
    with (destination / "ExportOptions.plist").open("xb") as stream:
        plistlib.dump(export_options(profile, team), stream)


if __name__ == "__main__":
    try:
        archive, manifest, work = map(Path, sys.argv[1:4])
        main(archive, manifest, work, sys.argv[4])
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Internal iOS Alpha archive gate: {error}")
