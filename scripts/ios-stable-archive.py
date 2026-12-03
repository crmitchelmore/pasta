#!/usr/bin/env python3
"""Record Duo preflight and signed device archive evidence for iOS-only Stable."""

import hashlib
import importlib.util
import json
import os
import plistlib
import re
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("internal_archive",
                                               Path(__file__).with_name("internal-ios-alpha-export.py"))
internal_archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(internal_archive)


def verify_candidate(manifest, runtime, preflight_sdk, options):
    if (manifest.get("train") != "stable" or manifest.get("publicationScope") != "ios-only"
            or manifest.get("distribution") is not None or set(manifest["surfaces"]) != {"ios"}
            or manifest["surfaces"]["ios"]["toolchain"] != "Xcode 27.2"):
        raise ValueError("Expected the frozen iOS-only Stable manifest")
    if not re.fullmatch(r"27\.[1-9]\d*(?:\.\d+)?", runtime) or preflight_sdk != "27.2":
        raise ValueError("Native Duo runtime or preflight SDK does not meet the frozen toolchain")
    if (options.get("method") != "app-store-connect" or options.get("destination") != "upload"
            or options.get("testFlightInternalTestingOnly") is not False
            or options.get("manageAppVersionAndBuildNumber") is not False):
        raise ValueError("Export is not a separately numbered App Store-eligible upload")


def signed_app_cdhash(app):
    identity = internal_archive.capture("codesign", "-dvvv", str(app)).stderr.decode()
    cdhash = re.search(r"^CDHash=([a-f0-9]{40})$", identity, re.MULTILINE)
    if not cdhash:
        raise ValueError("Missing signed archive code directory hash")
    return cdhash[1]


def main(archive, manifest_path, export, receipt):
    raw_manifest = manifest_path.read_bytes()
    manifest = json.loads(raw_manifest)
    options = plistlib.loads(export.read_bytes())
    item = manifest["surfaces"]["ios"]
    runtime, preflight_sdk = os.environ["DUO_RUNTIME"], os.environ["DUO_SDK"]
    verify_candidate(manifest, runtime, preflight_sdk, options)
    team = os.environ["APPLE_TEAM_ID"]
    sdk, profile, _ = internal_archive.verify_archive(archive, manifest_path, team)
    if (sdk != preflight_sdk or options.get("teamID") != team
            or options.get("provisioningProfiles") != {"com.pasta.ios": profile["UUID"]}):
        raise ValueError("The signed device archive must use the same SDK and distribution profile")
    app = archive / "Products/Applications/PastaIOS.app"
    evidence = dict(tag=manifest["tag"], manifestHash=hashlib.sha256(raw_manifest).hexdigest(), source=manifest["source"],
                    version=item["version"], build=item["build"], bundle="com.pasta.ios",
                    toolchain=item["toolchain"], sdk=sdk, device="iPhone Duo", runtime=runtime,
                    signedArchiveVerified=True, signedAppCDHash=signed_app_cdhash(app), run=int(os.environ["GITHUB_RUN_ID"]),
                    attempt=int(os.environ["GITHUB_RUN_ATTEMPT"]))
    receipt.write_text(json.dumps(evidence) + "\n")


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
