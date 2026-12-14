"""Build and verify the Omega Apps source from explicitly reviewed public releases."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import sys
import tempfile
import zipfile
from urllib.parse import quote
from xml.parsers.expat import ExpatError

import public
from ipa import inspect_ipa, require

HERE = Path(__file__).resolve().parent
CATALOG = HERE / "catalog.json"
OUTPUT = HERE.parents[1] / "omega-apps.json"
WEBSITE = f"https://github.com/{public.HOST}"
RAW = f"https://raw.githubusercontent.com/{public.HOST}"


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "Duplicate key in catalog")
    return obj


def load_catalog():
    data = json.loads(CATALOG.read_bytes(), object_pairs_hook=unique)
    require("omega-locsim" in data and set(data) <= public.NAMES.keys(), "Unknown or missing app")
    identifiers = set()
    for slug, app in data.items():
        require(app["name"] == {"omega-locsim": "Omega LocSim", "omega-store": "Omega Store"}[slug],
                "Unexpected public app name")
        bundle = app["bundleIdentifier"]
        require(re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle) and
                bundle not in identifiers, "Invalid or duplicate bundle ID")
        if slug == "omega-locsim":
            require(bundle == "com.omega.locsim", "Unexpected LocSim identifier")
        else:
            require(bundle == "com.omega.store", "Unexpected Store identifier")
        identifiers.add(bundle)
        require(re.fullmatch("#[0-9a-fA-F]{6}", app["tintColor"]), "Invalid app color")
        require(app["description"].strip() and app["subtitle"].strip(), "Missing description")
        require(isinstance(app["entitlementPaths"], list) and
                (slug != "omega-locsim" or app["entitlementPaths"]), "Check target entitlements")
        versions = set()
        for pin in app["releases"]:
            public.release_tag(slug, pin)
            require(pin["version"] not in versions, "Duplicate marketing version")
            versions.add(pin["version"])
            require(re.fullmatch(public.HASH, pin["sha256"]) and
                    re.fullmatch(r"[0-9a-f]{40}", pin["commit"]) and pin["notes"].strip(),
                    "Release needs an approved IPA digest, commit and notes")
        require(versions, "Do not list unreleased apps")
    return data


def raw_file(commit, path):
    require(path and not set(path.split("/")).intersection({"", ".", ".."}) and "\\" not in path,
            "Expected a repository-relative path")
    return f"{RAW}/{commit}/{quote(path)}"


def icon_url(app, commit):
    url = raw_file(commit, app["iconPath"])
    data = public.fetch(url, 8 * 1024**2)
    require(data.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR") and len(data) >= 33
            and data.endswith(b"IEND\xaeB\x60\x82"), "Expected a PNG icon")
    w, h = struct.unpack_from(">II", data, 16)
    require(w == h and 180 <= w <= 4096, "Use a square app icon")
    return url


def capabilities(app, commit):
    keys = set()
    for path in app["entitlementPaths"]:
        obj = plistlib.loads(public.fetch(raw_file(commit, path), 256 * 1024))
        require(isinstance(obj, dict) and not obj.get("get-task-allow"),
                "Expected release target entitlements")
        keys.update(k for k, value in obj.items() if value is not False)
    return keys - {"application-identifier", "com.apple.developer.team-identifier"}


def build_version(slug, app, pin, nested):
    tag = public.release_tag(slug, pin)
    release = public.api(public.HOST, "/releases/tags/" + tag)
    ipa, _ = public.release_pin(slug, pin, release, reviewed=True)
    data = public.download(ipa, public.MAX_IPA)
    build, minimum, privacy = inspect_ipa(data, app, pin["version"], nested)
    entitlements = capabilities(app, pin["commit"])
    version = {
        "version": pin["version"],
        "buildVersion": build,
        "date": release["published_at"],
        "localizedDescription": pin["notes"],
        "downloadURL": ipa["browser_download_url"],
        "size": len(data),
        "sha256": pin["sha256"],
        "minOSVersion": minimum,
    }
    return version, entitlements, privacy


def build_app(slug, app, nested):
    pins = sorted(app["releases"], key=lambda p: tuple(map(int, p["version"].split("."))),
                  reverse=True)
    icon = icon_url(app, pins[0]["commit"])
    versions, keys, privacy = [], set(), {}
    for pin in pins:
        version, declared, usage = build_version(slug, app, pin, nested)
        versions.append(version)
        keys.update(declared)
        for name, description in usage.items():
            privacy.setdefault(name, description)  # Newest description wins.
    latest = versions[0]
    return {
        "name": app["name"],
        "bundleIdentifier": app["bundleIdentifier"],
        "developerName": "Omega",
        "subtitle": app["subtitle"],
        "localizedDescription": app["description"],
        "iconURL": icon,
        "tintColor": app["tintColor"],
        "category": "utilities",
        "versions": versions,
        "appPermissions": {"entitlements": sorted(keys), "privacy": dict(sorted(privacy.items()))},
        # Older readers use flat fields. Generate both from the same verified version.
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
    }


def render(catalog):
    public.check_host()
    apps = [build_app("omega-locsim", catalog["omega-locsim"], ())]
    if "omega-store" in catalog:
        approved = {v["sha256"] for v in apps[0]["versions"]}
        apps.append(build_app("omega-store", catalog["omega-store"], approved))
    source = {
        "name": "Omega Apps",
        "identifier": "com.omega.apps",
        "version": 2,
        "sourceURL": public.CANONICAL,
        "subtitle": "Public iOS releases from Omega.",
        "description": "Browse verified public releases of Omega apps for iPhone and iPad. "
                       "The IPA files are unsigned and require signing before installation.",
        "website": WEBSITE + "/releases",
        "iconURL": apps[0]["iconURL"],
        "tintColor": apps[0]["tintColor"],
        "featuredApps": [a["bundleIdentifier"] for a in apps],
        "apps": apps,
        "news": [],
    }
    return (json.dumps(source, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def run(command):
    catalog = load_catalog()
    if command == "discover":
        public.check_host()
        pending = list(public.discover(catalog))
        if not pending:
            print("No new matching public releases.")
        for slug, proposal in pending:
            print(f"Review {slug} before adding release notes and approving this entry:")
            print(json.dumps(proposal, indent=2))
        return
    expected = render(catalog)
    if command == "build":
        with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as temp:
            new = Path(temp) / OUTPUT.name
            new.write_bytes(expected)
            os.replace(new, OUTPUT)
    else:
        require(OUTPUT.read_bytes() == expected,
                "omega-apps.json differs from verified releases. Run source.py build and review.")
        if command == "check-live":
            require(public.fetch(public.CANONICAL) == expected, "Hosted source differs from local")
    print(f"{command} OK | {OUTPUT.name} | sha256 {public.sha256(expected)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("discover", "build", "check", "check-live"))
    try:
        run(parser.parse_args().command)
    except (ValueError, KeyError, TypeError, OSError, zipfile.BadZipFile, plistlib.InvalidFileException,
            ExpatError, EOFError, struct.error) as error:
        sys.exit(f"Omega Apps stopped: {error}")
