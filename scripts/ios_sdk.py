"""All iOS release trains must link the SDK that enables native Duo side bars."""

import re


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
