#!/usr/bin/env python3
"""Fetch (or create) the Developer ID provisioning profile the Mac app needs for its iCloud entitlement
(CloudKit stats sync, container iCloud.com.app.FreeFlow) and save it to
scripts/signing/FreeFlow_DeveloperID.provisionprofile, where sign-freeflow-app.sh embeds it.

Uses the App Store Connect API key from the environment (never printed):
    vault run appstore-api-key -- python3 scripts/mac-cloudkit-profile.py
Needs: pip install pyjwt cryptography. Env: issuer_id, key_id, p8.
"""
import base64
import json
import os
import plistlib
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request

import jwt

BUNDLE_ID = "sh.jng.FreeFlow"
CONTAINER = "iCloud.com.app.FreeFlow"
NAME = f"Free Flow Mac Developer ID CloudKit ({BUNDLE_ID})"  # profile names are unique per team
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "signing", "FreeFlow_DeveloperID.provisionprofile")
CONTEXT = ssl.create_default_context(cafile="/etc/ssl/cert.pem") if os.path.exists("/etc/ssl/cert.pem") else None


def token():
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["issuer_id"], "iat": now, "exp": now + 1100, "aud": "appstoreconnect-v1"},
        os.environ["p8"], algorithm="ES256", headers={"kid": os.environ["key_id"], "typ": "JWT"})


def call(method, path, body=None):
    req = urllib.request.Request(
        "https://api.appstoreconnect.apple.com" + path, method=method,
        data=json.dumps(body).encode() if body else None,
        headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, context=CONTEXT) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def entitlements(raw):
    xml = subprocess.run(["security", "cms", "-D"], input=raw, capture_output=True, check=True).stdout
    return plistlib.loads(xml)


def main():
    s, d = call("GET", f"/v1/bundleIds?filter[identifier]={BUNDLE_ID}")
    hits = [b for b in d.get("data", []) if b["attributes"]["identifier"] == BUNDLE_ID]
    if not hits:
        sys.exit(f"App ID {BUNDLE_ID} not found ({s})")
    bid = hits[0]["id"]

    raw = None
    s, d = call("GET", f"/v1/bundleIds/{bid}/profiles?limit=50")
    for p in d.get("data", []):
        a = p["attributes"]
        if a["profileType"] == "MAC_APP_DIRECT" and a["profileState"] == "ACTIVE" and a["name"] == NAME:
            raw = base64.b64decode(a["profileContent"])
            print("using existing profile", p["id"], a["expirationDate"][:10])
            break
    if raw is None:
        s, certs = call("GET", "/v1/certificates?limit=50")
        dev = [c for c in certs.get("data", []) if c["attributes"]["certificateType"] == "DEVELOPER_ID_APPLICATION"]
        if not dev:
            sys.exit("No Developer ID Application certificate on the team")
        body = {"data": {"type": "profiles", "attributes": {"name": NAME, "profileType": "MAC_APP_DIRECT"},
                         "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bid}},
                                           "certificates": {"data": [{"type": "certificates", "id": c["id"]} for c in dev]}}}}
        s, p = call("POST", "/v1/profiles", body)
        if s != 201:
            sys.exit(f"profile create failed {s}: {[e.get('detail') for e in p.get('errors', [])]}")
        raw = base64.b64decode(p["data"]["attributes"]["profileContent"])
        print("created profile", p["data"]["id"])

    pl = entitlements(raw)
    ent = pl["Entitlements"]
    if CONTAINER not in ent.get("com.apple.developer.icloud-container-identifiers", []):
        sys.exit(f"Profile lacks {CONTAINER}: attach the container to the App ID in the developer portal")
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "wb") as f:
        f.write(raw)
    print("saved", OUT, pl["UUID"], "expires", pl["ExpirationDate"], "env", ent.get("com.apple.developer.icloud-container-environment"))


if __name__ == "__main__":
    main()
