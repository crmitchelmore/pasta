"""Select an available iOS runtime and one of its supported iPhone device types."""
import json
import sys


def select(runtimes):
    preferred = ("iPhone 17", "iPhone 16", "iPhone 16e", "iPhone 15")
    pairs = []
    for runtime in runtimes:
        if runtime["platform"] != "iOS" or not runtime["isAvailable"]:
            continue
        version = tuple(int(part) for part in runtime["version"].split("."))
        for device in runtime.get("supportedDeviceTypes", []):
            if device["productFamily"] != "iPhone":
                continue
            name = device["name"]
            rank = preferred.index(name) if name in preferred else len(preferred)
            pairs.append((version, -rank, runtime["identifier"], device["identifier"]))
    if not pairs:
        raise SystemExit("No available iOS simulator runtime advertises a supported iPhone")
    return max(pairs)[2:]


if __name__ == "__main__":
    print(*select(json.load(sys.stdin)["runtimes"]), sep="\t")
