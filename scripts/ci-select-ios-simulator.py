"""Select an available iOS runtime and one of its supported iPhone device types."""
import json
import os
import sys


def select(runtimes, required_model=None):
    preferred = ("iPhone 17", "iPhone 16", "iPhone 16e", "iPhone 15")
    pairs = []
    for runtime in runtimes:
        if runtime["platform"] != "iOS" or not runtime["isAvailable"]:
            continue
        version = tuple(int(part) for part in runtime["version"].split("."))
        if required_model == "iPhone Duo" and version < (27, 1):
            continue
        for device in runtime.get("supportedDeviceTypes", []):
            if device["productFamily"] != "iPhone":
                continue
            name = device["name"]
            if required_model and name != required_model:
                continue
            rank = preferred.index(name) if name in preferred else len(preferred)
            pairs.append((version, -rank, runtime["identifier"], device["identifier"]))
    if not pairs and required_model:
        raise SystemExit(f"No available iOS simulator runtime advertises {required_model}")
    if not pairs:
        raise SystemExit("No available iOS simulator runtime advertises a supported iPhone")
    return max(pairs)[2:]


if __name__ == "__main__":
    print(*select(json.load(sys.stdin)["runtimes"], os.environ.get("PASTA_REQUIRED_IOS_SIMULATOR")), sep="\t")
