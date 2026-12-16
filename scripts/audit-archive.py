#!/usr/bin/env python3
"""Inspect a device app/xcarchive. Does not upload a build or assert approval."""
import argparse
import plistlib
from pathlib import Path
import re
import subprocess
import sys


def load_plist(path):
    return plistlib.loads(path.read_bytes())


def public_host(name):
    return (isinstance(name, str) and len(name) <= 253 and "." in name
            and not re.search(r"(?:^|\.)(?:example\.(?:com|net|org)|test|local|invalid|example)$", name)
            and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
                    for part in name.split(".")))


def audit(app, edition, store):
    issues = []
    def check(condition, message):
        if not condition:
            issues.append(message)

    info = load_plist(app / "Info.plist")
    phone = edition == "phone"
    name = "ClawLensPhone" if phone else "ClawLens"
    check(info.get("CFBundleExecutable") == name, "Unexpected target executable")
    check(info.get("DTPlatformName") == "iphoneos", "Build for a device, not Simulator")
    check(not info.get("UISupportedExternalAccessoryProtocols"), "External accessory protocol declared")
    check(not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"), "Unrestricted transport policy")
    privacy = load_plist(app / "PrivacyInfo.xcprivacy")
    check(privacy.get("NSPrivacyTracking") is False, "Unexpected tracking declaration")
    types = {i["NSPrivacyCollectedDataType"] for i in privacy["NSPrivacyCollectedDataTypes"]}
    check(("NSPrivacyCollectedDataTypePhotosorVideos" in types) != phone, "Wrong camera privacy declaration")
    for page in ("Privacy", "Terms", "Support"):
        check((app / (page + ".txt")).is_file(), "Missing offline " + page)
    check((app / "Wearables.txt").is_file() != phone, "Wrong glasses privacy resource")
    frameworks = list((app / "Frameworks").glob("*.framework"))
    sdk = sorted(f.stem for f in frameworks if f.name.startswith("MWDAT"))
    print("Edition", edition, "· SDK frameworks", ", ".join(sdk) or "none")
    print("SDK privacy manifests", sum(len(list(f.rglob("*.xcprivacy"))) for f in frameworks if f.stem in sdk))
    executables = [app / info["CFBundleExecutable"]] + [
        f / load_plist(f / "Info.plist")["CFBundleExecutable"] for f in frameworks
    ] + list((app / "Frameworks").glob("*.dylib"))
    external = []
    for file in executables:
        deps = subprocess.check_output(["otool", "-L", str(file)], text=True)
        if "ExternalAccessory.framework/" in deps:
            external.append(file.name)
        if phone:
            check("MWDAT" not in deps, "Wearables dependency in phone binary")
    print("ExternalAccessory linked by", ", ".join(external) or "none")
    if phone:
        check(not sdk and not external, "Phone binary must exclude Meta and ExternalAccessory")
        for key in ("MWDAT", "CFBundleURLTypes", "NSCameraUsageDescription", "NSBluetoothAlwaysUsageDescription",
                    "NSBonjourServices", "ClawLensRegistrationMode", "UIBackgroundModes"):
            check(key not in info, "Unexpected phone Info.plist key " + key)
        check(info.get("UIDeviceFamily") == [1], "Phone listing assumes iPhone only")
    else:
        check(sdk == ["MWDATCamera", "MWDATCore", "MWDATDisplay"], "Unexpected DAT package contents")
        check((app / "ThirdPartyNotices.txt").exists(), "Missing SDK notices")
        check(info["MWDAT"]["Analytics"]["OptOut"] is True, "SDK analytics opt-out is missing")
        if store:
            check(not external, "Resolve the Meta iOS distribution warning before submitting a DAT build")
            host = info.get("ClawLensUniversalLinkHost", "")
            dat = info["MWDAT"]
            check(info.get("ClawLensRegistrationMode") == "production" and public_host(host)
                  and dat.get("AppLinkURLScheme") == "https://" + host + "/wearables",
                  "Configure a production HTTPS callback")
            check(str(dat.get("MetaAppID", "")) not in ("", "0") and dat.get("ClientToken")
                  and dat.get("TeamID"), "Configure the matching Meta app, client token and team")
    if store:
        bundle = info.get("CFBundleIdentifier", "")
        check(bundle and not bundle.startswith("org.example."), "Set your registered bundle identifier")
        check(public_host(info.get("ClawLensSiteHost")), "Configure the public policy and support website")
        signature = subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], capture_output=True)
        check(signature.returncode == 0, "A valid signed build is required")
        ent = subprocess.run(["codesign", "-d", "--entitlements", ":-", str(app)], capture_output=True)
        signed = plistlib.loads(ent.stdout) if ent.returncode == 0 and ent.stdout else {}
        check(signed.get("application-identifier", "").endswith("." + bundle), "Verify signed App ID")
        if not phone:
            check("applinks:" + host in signed.get("com.apple.developer.associated-domains", []),
                  "Verify signed Associated Domains")
            check(signed.get("com.apple.developer.team-identifier") == dat.get("TeamID"), "Verify the Meta team ID")
    return issues


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact", type=Path)
    parser.add_argument("--edition", choices=("phone", "glasses"), required=True)
    parser.add_argument("--store", action="store_true", help="Also require local signing, website & production settings")
    args = parser.parse_args()
    app = args.artifact.resolve()
    if app.suffix == ".xcarchive":
        apps = list((app / "Products/Applications").glob("*.app"))
        if len(apps) != 1:
            sys.exit("Expected exactly one archived application")
        app = apps[0]
    try:
        errors = audit(app, args.edition, args.store)
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(f"Archive inspection failed ({type(error).__name__}). Check the device build and Xcode tools.")
    if errors:
        sys.exit("\n".join("BLOCKED — " + message for message in errors))
    print("Local checks passed. Device testing and review are separate.")


if __name__ == "__main__":
    main()
