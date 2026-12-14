"""Offline checks use synthetic ZIPs and mocked public metadata. No real IPAs are stored."""

import io
import json
from pathlib import Path
import plistlib
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import public
import source
from ipa import inspect_ipa

LOCSIM = {"name": "Omega LocSim", "bundleIdentifier": "com.omega.locsim"}
STORE = {"name": "Omega Store", "bundleIdentifier": "example.test.store"}
PRIVACY = {"NSLocalNetworkUsageDescription": "Local connection."}
TAG = "omega-store-v1.0.0"
FILE = "Omega-Store.ipa"
COMMIT = "c" * 40


def package(app=LOCSIM, *, extra=None, signed=False, marker=b"", **overrides):
    info = dict(CFBundleDisplayName=app["name"], CFBundleIdentifier=app["bundleIdentifier"],
                CFBundleSupportedPlatforms=["iPhoneOS"], CFBundleShortVersionString="1.0.0",
                CFBundleExecutable="Demo", CFBundlePackageType="APPL", CFBundleVersion="7",
                MinimumOSVersion="17.4", **PRIVACY)
    info.update(overrides)
    commands = struct.pack("<6I", 0x32, 24, 2, 0, 0, 0)
    if signed:
        commands += struct.pack("<4I", 0x1D, 16, 0, 0)
    header = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 1 + signed, len(commands), 0, 0)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("Payload/Demo.app/Info.plist", plistlib.dumps(info))
        z.writestr("Payload/Demo.app/Demo", header + commands + marker)
        for name, value in (extra or {}).items():
            z.writestr("Payload/Demo.app/" + name, value)
    return buf.getvalue()


def store_release():
    data = package(STORE)
    file_hash = public.sha256(data)
    checksum = f"{file_hash}  {FILE}\n".encode()
    url = f"https://github.com/{public.HOST}/releases"
    assets = [{"name": name, "size": len(body), "state": "uploaded",
               "browser_download_url": f"{url}/download/{TAG}/{name}",
               "digest": "sha256:" + public.sha256(body)}
              for name, body in [(FILE, data), (FILE + ".sha256", checksum)]]
    release = dict(tag_name=TAG, draft=False, prerelease=False, published_at="2026-01-02T03:04:05Z",
                   html_url=f"{url}/tag/{TAG}", assets=assets)
    pin = dict(version="1.0.0", sha256=file_hash, commit=COMMIT, notes="Example.")
    return release, pin, data, checksum


class PackageTests(unittest.TestCase):
    def test_reads_unsigned_release_and_privacy(self):
        self.assertEqual(inspect_ipa(package(), LOCSIM, "1.0.0"), ("7", "17.4", PRIVACY))

    def test_rejects_mislabelled_and_development_payloads(self):
        for opts in ({"signed": True}, {"marker": b"StikPair"}, {"CFBundleVersion": 7},
                     {"CFBundleShortVersionString": "1.0.1"}, {"CFBundleIdentifier": "wrong"},
                     {"CFBundleSupportedPlatforms": ["iPhoneSimulator"]},
                     {"NSLocalNetworkUsageDescription": 1}):
            with self.subTest(opts=opts), self.assertRaises(ValueError):
                inspect_ipa(package(**opts), LOCSIM, "1.0.0")

    def test_rejects_extra_content(self):
        for name in ["embedded.mobileprovision", "_CodeSignature/CodeResources", "Demo.debug.dylib",
                     "Private.ipa", "nested.app/Info.plist", "../second.app/Info.plist", "test.p12",
                     "ID.MOBILEDEVICEPAIRING", "locsim.devicepackage", "test.pem", "test.pfx", "test.pkcs12"]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                inspect_ipa(package(extra={name: b"bad"}), LOCSIM, "1.0.0")

    def test_approved_embedded_public_package_only(self):
        nested = package()
        data = package(STORE, marker=b"get-task-allow", extra={"Catalog/LocSim.ipa": nested})
        for approved in ((), {"0" * 64}):
            with self.assertRaises(ValueError):
                inspect_ipa(data, STORE, "1.0.0", approved)
        self.assertEqual(inspect_ipa(data, STORE, "1.0.0", {public.sha256(nested)})[0], "7")
        with self.assertRaises(ValueError):
            inspect_ipa(package(STORE, signed=True), STORE, "1.0.0")

    def test_extension_privacy_and_signature(self):
        for signed in (False, True):
            with zipfile.ZipFile(io.BytesIO(package(signed=signed, NSCameraUsageDescription="Photo."))) as z:
                extra = {"PlugIns/Test.appex/" + n.split("/")[-1]: z.read(n) for n in z.namelist()}
            data = package(extra=extra)
            if signed:
                with self.assertRaises(ValueError):
                    inspect_ipa(data, LOCSIM, "1.0.0")
            else:
                self.assertEqual(inspect_ipa(data, LOCSIM, "1.0.0")[2]["NSCameraUsageDescription"],
                                 "Photo.")


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.release, self.pin, self.data, self.checksum = store_release()
        api = patch("public.api", side_effect=lambda repo, path:
                    {"sha": COMMIT} if path.startswith("/commits") else self.release)
        fetch = patch("public.fetch", side_effect=lambda url, limit:
                      self.data if url.endswith(".ipa") else self.checksum)
        self.api = api.start()
        self.addCleanup(api.stop)
        self.fetch = fetch.start()
        self.addCleanup(fetch.stop)

    def build(self):
        return source.build_version("omega-store", {**STORE, "entitlementPaths": []}, self.pin, ())

    def test_public_store_asset_and_string_build(self):
        version, keys, usage = self.build()
        self.assertTrue(version["downloadURL"].endswith("/" + TAG + "/" + FILE))
        self.assertEqual(version["buildVersion"], "7")
        self.assertEqual(version["sha256"], public.sha256(self.data))
        self.assertEqual((keys, usage), (set(), PRIVACY))

    def test_rejects_draft_prerelease_and_unknown_tag(self):
        for opts in ({"draft": True}, {"prerelease": True}, {"tag_name": "dev"}):
            with self.subTest(opts=opts), patch.dict(self.release, opts), self.assertRaises(ValueError):
                self.build()

    def test_rejects_different_asset_or_url(self):
        for opts in ({"name": "Omega-Store-personal.ipa"}, {"browser_download_url": "file:///demo"},
                     {"size": 1}, {"digest": None}, {"state": "pending"}):
            with self.subTest(opts=opts), patch.dict(self.release["assets"][0], opts), self.assertRaises(ValueError):
                self.build()

    def test_rejects_changed_commit_or_digest_before_ipa_read(self):
        for opts in ({"commit": "d" * 40}, {"sha256": "f" * 64}):
            with patch.dict(self.pin, opts), self.assertRaises(ValueError):
                self.build()
        self.fetch.assert_not_called()

    def test_rejects_tampering_and_wrong_checksum_filename(self):
        self.data = b"x" + self.data[1:]
        with self.assertRaises(ValueError):
            self.build()
        self.checksum = self.checksum.replace(b"Store", b"Other")
        self.release["assets"][1]["digest"] = "sha256:" + public.sha256(self.checksum)
        with self.assertRaisesRegex(ValueError, "Checksum"):
            self.build()

    def test_reports_new_public_store_without_approving_or_fetching_ipa(self):
        self.release["assets"].append({"name": "omega-locsim-1.0.0-unsigned.ipa"})
        self.api.side_effect = [[self.release], {"sha": COMMIT}]
        catalog = {}
        self.assertEqual(list(public.discover(catalog)), [
            ("omega-store", dict(version="1.0.0", tag=TAG, commit=COMMIT, sha256=self.pin["sha256"]))])
        self.assertFalse(catalog)
        self.assertEqual(self.fetch.call_count, 1)
        self.assertTrue(self.fetch.call_args.args[0].endswith(".sha256"))

    def test_skips_unrelated_or_unpublished_releases_and_checks_next_page(self):
        self.api.side_effect = [[dict(tag_name="unrelated", draft=False, prerelease=False)] * 100,
                                [{"draft": True}, {"draft": False, "prerelease": True}]]
        self.assertEqual(list(public.discover({})), [])
        self.assertEqual(self.api.call_count, 2)

    def test_rejects_non_public_host_or_branch_change(self):
        for values in ({"private": True}, {"visibility": "private"}, {"default_branch": "dev"}):
            meta = dict(private=False, visibility="public", default_branch="main", full_name=public.HOST)
            self.api.side_effect = [{**meta, **values}]
            with self.assertRaises(ValueError):
                public.check_host()

    def test_rejects_foreign_or_unencrypted_hosts(self):
        for url in ("http://github.com/app", "https://github.com.example/app", "file:///private"):
            with self.assertRaises(ValueError):
                public.github_url(url)


class SourceTests(unittest.TestCase):
    def test_committed_source_and_legacy_fields(self):
        catalog = source.load_catalog()
        doc = json.loads(source.OUTPUT.read_bytes(), object_pairs_hook=source.unique)
        self.assertEqual((doc["name"], doc["version"], doc["sourceURL"]),
                         ("Omega Apps", 2, public.CANONICAL))
        self.assertEqual(len(doc["apps"]), len(catalog))
        by_id = {a["bundleIdentifier"]: a for a in doc["apps"]}
        self.assertEqual(doc["featuredApps"], list(by_id))
        for slug, spec in catalog.items():
            app = by_id[spec["bundleIdentifier"]]
            self.assertNotIn("marketplaceID", app)
            self.assertEqual(app["name"], spec["name"])
            self.assertIsInstance(app["appPermissions"]["privacy"], dict)
            self.assertIsInstance(app["appPermissions"]["entitlements"], list)
            pins = sorted(spec["releases"], key=lambda p: list(map(int, p["version"].split("."))),
                          reverse=True)
            self.assertEqual(len(pins), len(app["versions"]))
            for pin, version in zip(pins, app["versions"]):
                tag = public.release_tag(slug, pin)
                name = public.NAMES[slug].format(version=pin["version"])
                self.assertEqual(version["downloadURL"], f"{source.WEBSITE}/releases/download/{tag}/{name}")
                self.assertIsInstance(version["buildVersion"], str)
                self.assertNotIn("Build", version)
                self.assertEqual(version["version"], pin["version"])
                self.assertEqual(version["sha256"], pin["sha256"])
                self.assertTrue(0 < version["size"] < 2**31)
            current = app["versions"][0]
            for old, new in [("version", "version"), ("size", "size"), ("downloadURL", "downloadURL"),
                             ("versionDate", "date"), ("versionDescription", "localizedDescription")]:
                self.assertEqual(app[old], current[new])

    def test_duplicate_or_unrecognized_catalog_entries_fail(self):
        with self.assertRaises(ValueError):
            source.unique([("x", 1), ("x", 2)])
        catalog = source.load_catalog()
        app = catalog["omega-locsim"]
        for modified in ({"unrelated": app}, {"omega-locsim": {**app, "releases": app["releases"] * 2}},
                         {"omega-locsim": {**app, "bundleIdentifier": "com.other.app"}}):
            with patch.object(Path, "read_bytes", return_value=json.dumps(modified).encode()):
                with self.assertRaises(ValueError):
                    source.load_catalog()

    def test_on_failure_the_previous_source_is_untouched(self):
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory) / "omega-apps.json"
            dest.write_bytes(b"previous")
            with patch.object(source, "OUTPUT", dest):
                with patch.object(source, "render", side_effect=ValueError("invalid")):
                    with self.assertRaises(ValueError):
                        source.run("build")
                with patch.object(source, "render", return_value=b"new"):
                    with self.assertRaises(ValueError):
                        source.run("check")
                self.assertEqual(dest.read_bytes(), b"previous")

    def test_check_live_compares_remote_bytes(self):
        expected = source.OUTPUT.read_bytes()
        with patch.object(source, "render", return_value=expected), patch("public.fetch", return_value=b"bad"):
            with self.assertRaisesRegex(ValueError, "Hosted"):
                source.run("check-live")
