#!/usr/bin/env python3
"""Check the full Git index for common release mistakes. Run after staging.

This reads the blobs that would be committed, including unchanged tracked files.
It does not inspect history, untracked files, or unstaged edits. Review the diff
and the intended commit identity as well.
"""

import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError

ROOT = Path(__file__).resolve().parent.parent
PRIVATE_PATH = re.compile(
    r"(?:^|/)(?:xcuserdata|DerivedData|\.DS_Store|\.env(?!\.example$)(?:\.[^/]*)?|(?:[^/]*\.)?local\.xcconfig|"
    r"[^/]+\.(?:xcuserdatad|xcuserstate|xcarchive|xcresult|backup|bak|mobileprovision|"
    r"provisionprofile|p12|pfx|p8|key|pem|ipa|cer|secrets|dSYM|dSYM\.zip))(?:/|$)", re.I
)
RULES = {
    "absolute home path": re.compile(r"/(?:Users|home)/[^/\s]+|[A-Z]:\\Users\\", re.I),
    "personal source header": re.compile(r"^\s*//\s*Created by\s+", re.I | re.M),
    "private key": re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"),
    "possible API token": re.compile(
        r"\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|AIza)[a-zA-Z0-9_-]{16,}"
        r"|\bBearer\s+[a-zA-Z0-9._~+/=-]{24,}"
    ),
    "literal signing or Meta configuration": re.compile(
        r'\b(?:DEVELOPMENT_TEAM|DevelopmentTeam|META_CLIENT_TOKEN|META_APP_ID)\b'
        r'(?:\[[^\]\n]+\])*"?[ \t]*=[ \t]*"?(?!0\b)[a-zA-Z0-9_-]+'
    ),
    "personal bundle identifier": re.compile(
        r'\b(?:CLAWLENS_(?:PHONE_)?BUNDLE_ID|PRODUCT_BUNDLE_IDENTIFIER)\b[ \t]*=[ \t]*"?(?!org\.example\.)[a-zA-Z0-9_-]+\.'
    ),
    "literal release host": re.compile(
        r'\b(?:META_UNIVERSAL_LINK_HOST|CLAWLENS_SITE_HOST)\b[ \t]*=[ \t]*"?[a-zA-Z0-9_-]+\.'
    ),
    "literal service credential": re.compile(
        r'\b[A-Z_]*(?:API_KEY|GATEWAY_TOKEN|CLIENT_SECRET|PASSWORD)\b[ \t]*=[ \t]*"?[A-Za-z0-9_./+|-]{8,}'
    ),
}
CREDENTIAL = re.compile(
    r'''\b\w*(?:api_?key|token|secret|password)\b["']?\s*(?::\s*String\??\s*)?[:=]\s*["']([^"'\s$\\]+)["']''', re.I
)
EMAIL = re.compile(r"[\w.%+-]+@([\w.-]+\.[a-zA-Z]{2,})")
SDK_SETTINGS = {
    "MetaAppID": "$(META_APP_ID)",
    "ClientToken": "$(META_CLIENT_TOKEN)",
    "TeamID": "$(DEVELOPMENT_TEAM)",
}


def check_png(data):
    """Read PNG chunks, including compressed text and provenance, without decoding pixels."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "invalid PNG signature"
    pos = 8
    while pos + 12 <= len(data):
        size = int.from_bytes(data[pos:pos + 4], "big")
        kind = data[pos + 4:pos + 8]
        pos += 12 + size
        if kind == b"IEND" and size == 0 and pos == len(data):
            return None
        if kind not in {b"IHDR", b"PLTE", b"IDAT", b"tRNS", b"sRGB", b"gAMA", b"cHRM", b"pHYs"}:
            return "PNG contains metadata or an unexpected chunk"
    return "truncated PNG"


def findings(path, data):
    if path.suffix.lower() == ".png":
        error = check_png(data)
        if error:
            yield error
        return
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        yield "unreviewed binary file"
        return
    if "\x00" in text:
        yield "unreviewed binary file"
        return

    if path == Path("Config/Phone/Info.plist"):
        info = plistlib.loads(data)
        if any(key in info for key in ("MWDAT", "UISupportedExternalAccessoryProtocols",
                                       "NSCameraUsageDescription", "NSBluetoothAlwaysUsageDescription")):
            yield "phone target must have no wearables keys"
    elif path.name == "Info.plist":
        try:
            sdk = plistlib.loads(data).get("MWDAT", {})
            if any(sdk.get(k) != v for k, v in SDK_SETTINGS.items()):
                yield "Meta configuration must use build settings"
        except (ValueError, AttributeError, ExpatError, plistlib.InvalidFileException):
            yield "invalid Info.plist"

    for reason, rule in RULES.items():
        match = rule.search(text)
        if match:
            number = text.count('\n', 0, match.start()) + 1
            yield f"line {number} — {reason}"

    is_test = any(part.endswith("Tests") for part in path.parts)
    for number, line in enumerate(text.splitlines(), 1):
        # Tests use short, human-readable dummy credentials.
        if any(len(m[1]) >= (32 if is_test else 8) for m in CREDENTIAL.finditer(line)):
            yield f"line {number} — possible inline credential"
        if is_test:
            for domain in EMAIL.findall(line):
                if domain.lower() not in {"example.com", "example.org", "example.net"} and not (
                    domain.lower().endswith((".example", ".invalid", ".test"))
                ):
                    yield f"line {number} — use an example email in tests"


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def main():
    entries = git("ls-files", "--stage", "-z").split(b"\x00")[:-1]
    if not entries:
        sys.exit("Nothing to check. Stage the release files first.")
    failed = False
    for entry in entries:
        metadata, name = entry.split(b"\t", 1)
        mode, oid, stage = metadata.decode("ascii").split()
        path = Path(os.fsdecode(name))
        if PRIVATE_PATH.search(str(path)):
            print(f"{path}: user-specific, backup or credential file", file=sys.stderr)
            failed = True
            continue
        if mode not in ("100644", "100755") or stage != "0":
            print(f"{path}: check symlink, submodule or unresolved merge", file=sys.stderr)
            failed = True
            continue
        for issue in findings(path, git("cat-file", "blob", oid)):
            print(f"{path}: {issue}", file=sys.stderr)
            failed = True
    if failed:
        sys.exit(1)
    print(f"Checked {len(entries)} indexed files. No release hygiene issues detected.")


if __name__ == "__main__":
    main()
