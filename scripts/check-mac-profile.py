#!/usr/bin/env python3
"""Checks that a Developer ID provisioning profile fits the app it is about to be embedded in.

macOS kills an app at launch when its embedded profile doesn't match the signature, so
sign-freeflow-app.sh stops before signing when any check here fails:
  1. the signing certificate (SHA-1) is one of the profile's DeveloperCertificates,
  2. the profile hasn't expired,
  3. every restricted entitlement the app is signed with is allowed by the profile.

usage: check-mac-profile.py <decoded profile plist> <signing entitlements plist> <codesign identity>
The identity is a SHA-1 hash or a certificate name, as given to codesign --sign.
"""
import datetime
import hashlib
import plistlib
import re
import subprocess
import sys


def identity_hashes(identity):
    """SHA-1 hashes of the code-signing identities that `identity` names."""
    if re.fullmatch(r"[0-9A-Fa-f]{40}", identity):
        return {identity.upper()}
    out = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True
    ).stdout
    hashes = set()
    for line in out.splitlines():
        m = re.match(r'\s*\d+\)\s+([0-9A-F]{40})\s+"(.*)"', line)
        if m and (m.group(2) == identity or identity in m.group(2)):
            hashes.add(m.group(1))
    return hashes


def as_list(value):
    return value if isinstance(value, list) else [value]


def allowed(app_value, profile_value):
    if isinstance(app_value, bool):
        return profile_value is True or profile_value == app_value
    for a in as_list(app_value):
        ok = False
        for p in as_list(profile_value):
            if not isinstance(p, str) or not isinstance(a, str):
                ok = ok or p == a
            elif p == a or p == "*" or (p.endswith("*") and a.startswith(p[:-1])):
                ok = True
        if not ok:
            return False
    return True


def restricted(key):
    # Entitlements that need a provisioning profile (sandbox, hardened-runtime and similar keys don't).
    return key.startswith("com.apple.developer.") or key == "com.apple.application-identifier"


def main():
    profile_path, entitlements_path, identity = sys.argv[1:4]
    with open(profile_path, "rb") as f:
        profile = plistlib.load(f)
    with open(entitlements_path, "rb") as f:
        entitlements = plistlib.load(f)
    problems = []

    certs = {hashlib.sha1(c).hexdigest().upper() for c in profile.get("DeveloperCertificates", [])}
    wanted = identity_hashes(identity)
    if not wanted:
        problems.append(f"no code-signing identity matches {identity!r} in the keychain")
    elif not (wanted & certs):
        problems.append(
            f"signing certificate {', '.join(sorted(wanted))} is not in the profile's DeveloperCertificates "
            f"({', '.join(sorted(certs)) or 'none'})"
        )

    expires = profile.get("ExpirationDate")
    if isinstance(expires, datetime.datetime):
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        now = datetime.datetime.now(datetime.timezone.utc)
        if expires <= now:
            problems.append(f"profile expired on {expires.isoformat()}")

    granted = profile.get("Entitlements", {})
    for key, value in sorted(entitlements.items()):
        if not restricted(key):
            continue
        if key not in granted:
            problems.append(f"entitlement {key} is not in the profile")
        elif not allowed(value, granted[key]):
            problems.append(f"entitlement {key}={value!r} is not allowed by the profile ({granted[key]!r})")

    if problems:
        for p in problems:
            print(f"check-mac-profile: {p}", file=sys.stderr)
        sys.exit(1)
    print(f"check-mac-profile: OK ({profile.get('Name', 'profile')}, {len(certs)} certificate(s))")


if __name__ == "__main__":
    main()
