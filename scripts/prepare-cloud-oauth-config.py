#!/usr/bin/env python3
"""Generate signed-bundle OAuth registration metadata, without logging credentials."""
from pathlib import Path
from typing import Optional
import argparse
import plistlib
import re
import stat

def generate(root: Path, profile: str, local_config: Optional[Path] = None) -> dict:
    public = plistlib.loads((root / "Config/CloudOAuthRegistrations.plist").read_bytes())
    assert public.get("formatVersion") == 1 and profile in {"qualification", "production"}, "Invalid OAuth profile"
    if not isinstance(public[profile], dict):
        raise ValueError("Invalid OAuth registration catalog")
    registrations = dict(public[profile])
    local = local_config or (root / "Config/CloudOAuth.local.plist")
    secrets = {}
    if local.is_file():
        empty = root / "Config/CloudOAuth.empty.plist"
        if local.resolve() == empty.resolve():
            if plistlib.loads(local.read_bytes()) != {}:
                raise ValueError("Public empty OAuth credential template must be empty")
        else:
            if stat.S_IMODE(local.stat().st_mode) & 0o077:
                raise ValueError("OAuth local configuration must be owner-only (0600)")
            secrets = plistlib.loads(local.read_bytes())
            if not isinstance(secrets, dict):
                raise ValueError("Invalid local OAuth configuration")
            local_registrations = secrets.get("registrations", {})
            if not isinstance(local_registrations, dict) or set(local_registrations) - {"qualification", "production"}:
                raise ValueError("Invalid local OAuth registration profiles")
            profile_registrations = local_registrations.get(profile, {})
            if not isinstance(profile_registrations, dict):
                raise ValueError("Invalid local OAuth registration catalog")
            registrations.update(profile_registrations)
    providers = {}
    for provider, entry in registrations.items():
        if provider not in {"oneDrive", "dropbox", "googleDrive"} or set(entry) != {"clientID"}:
            raise ValueError("Invalid OAuth provider registration")
        client_id = entry["clientID"]
        if not isinstance(client_id, str) or not re.fullmatch(r"[A-Za-z0-9._-]{3,200}", client_id):
            raise ValueError("Invalid public OAuth client ID")
        # Never include any other profile's credentials or account tokens.
        result = {"clientID": client_id}
        if provider == "googleDrive":
            credential = secrets.get(client_id, {}).get("desktopClientCredential")
            if credential is not None:
                if not isinstance(credential, str) or not re.fullmatch(r"GOCSPX-[A-Za-z0-9_-]{10,150}", credential):
                    raise ValueError("Invalid Google desktop registration credential")
                result["desktopClientCredential"] = credential
            elif profile == "production":
                raise ValueError("Production Google Desktop registration credential missing")
        providers[provider] = result
    return {"formatVersion": 1, "profile": profile, "providers": providers}

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--profile", choices=("qualification", "production"), required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--local-config", type=Path)
    args = parser.parse_args()
    value = generate(args.root, args.profile, args.local_config)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("wb") as f:
        plistlib.dump(value, f, fmt=plistlib.FMT_BINARY)
    # Desktop installed-app client credentials are distributable registration
    # metadata, not confidential server credentials or user tokens.
    args.output.chmod(0o644)
    print(f"OAuth {args.profile} registration configuration generated ({len(value['providers'])} provider(s)); no credentials logged.")
