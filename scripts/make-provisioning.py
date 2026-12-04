#!/usr/bin/env python3
"""Creates self-signed ad-hoc provisioning profiles for an unsigned device build.

rules_apple requires a provisioning_profile for device builds even when the
result is not signed with a real Apple certificate. The profiles generated here
only carry the bundle id/app group/aps-environment entries that Telegram-iOS
requests, and are signed with a throwaway self-signed certificate so that
`security cms`/`openssl smime` can read them.

Usage: make-provisioning.py <output-dir> <configuration.json>
"""
import datetime
import json
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import uuid

# Suffix -> profile base name expected by build-system/Make/BuildConfiguration.py.
TARGETS = {
    "": "Telegram",
    ".Share": "Share",
    ".NotificationContent": "NotificationContent",
    ".NotificationService": "NotificationService",
    ".SiriIntents": "Intents",
    ".Widget": "Widget",
    ".BroadcastUpload": "BroadcastUpload",
}

TEN_YEARS = 3650


def run(args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: make-provisioning.py <output-dir> <configuration.json>")

    out = pathlib.Path(sys.argv[1])
    config = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
    bundle_id = config["bundle_id"]
    team_id = config["team_id"]

    profiles = out / "profiles"
    certs = out / "certs"
    profiles.mkdir(parents=True, exist_ok=True)
    certs.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        key = tmp / "key.pem"
        cert = tmp / "cert.pem"
        cert_der = tmp / "cert.der"

        run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256",
            "-days", str(TEN_YEARS), "-nodes",
            "-keyout", str(key), "-out", str(cert),
            "-subj", "/CN=Blatomatica Ad Hoc/O=Blatomatica",
        ])
        run(["openssl", "x509", "-in", str(cert), "-outform", "der", "-out", str(cert_der)])
        shutil.copyfile(cert_der, certs / "blatomatica-adhoc.cer")

        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        expires = now + datetime.timedelta(days=TEN_YEARS)

        for suffix, name in TARGETS.items():
            app_id = f"{team_id}.{bundle_id}{suffix}"
            payload = {
                "AppIDName": f"Blatomatica {name}",
                "ApplicationIdentifierPrefix": [team_id],
                "CreationDate": now,
                "Platform": ["iOS"],
                "IsXcodeManaged": False,
                "DeveloperCertificates": [cert_der.read_bytes()],
                "ExpirationDate": expires,
                "Name": f"Blatomatica Ad Hoc {name}",
                "ProvisionedDevices": [],
                "TeamIdentifier": [team_id],
                "TeamName": "Blatomatica",
                "TimeToLive": TEN_YEARS,
                "UUID": str(uuid.uuid4()).upper(),
                "Version": 1,
                "Entitlements": {
                    "application-identifier": app_id,
                    "com.apple.developer.team-identifier": team_id,
                    "com.apple.security.application-groups": [f"group.{bundle_id}"],
                    "aps-environment": "development",
                    "get-task-allow": False,
                    "keychain-access-groups": [app_id],
                },
            }

            plist_path = tmp / f"{name}.plist"
            plist_path.write_bytes(plistlib.dumps(payload))
            run([
                "openssl", "smime", "-sign", "-binary",
                "-in", str(plist_path), "-signer", str(cert), "-inkey", str(key),
                "-outform", "der", "-nodetach", "-out", str(profiles / f"{name}.mobileprovision"),
            ])
            print(f"profile: {name} -> {app_id}")


if __name__ == "__main__":
    main()
