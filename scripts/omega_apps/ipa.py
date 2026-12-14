"""Read already hash-approved IPAs in memory. Never extract or run app code."""

import hashlib
import io
import plistlib
import re
import stat
import struct
import zipfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unsigned_arm64(data, *, locsim):
    """Reject signed, simulator and unrecognized executables."""
    require(len(data) >= 32, "Truncated Mach-O")
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", data)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "Expected arm64 executable")
    end = 32 + size
    require(end <= len(data) and 0 < count <= size // 8, "Bad Mach-O header")
    device = False
    offset = 32
    for _ in range(count):
        require(offset + 8 <= end, "Truncated load command")
        cmd, length = struct.unpack_from("<II", data, offset)
        require(length >= 8 and length % 8 == 0 and offset + length <= end, "Bad load command")
        require(cmd != 0x1D, "Signed executable (LC_CODE_SIGNATURE)")
        if cmd == 0x32:  # LC_BUILD_VERSION, PLATFORM_IOS
            require(length >= 24 and struct.unpack_from("<I", data, offset + 8)[0] == 2,
                    "Non-device build")
            device = True
        offset += length
    require(offset == end and device, "Missing iOS build information")
    # A signing app legitimately discusses entitlements and development flags.
    # These extra string checks apply only to the public import-only LocSim target.
    if locsim:
        binary = data.lower()
        for marker in (b"stikpair", b"get-task-allow", b".debug.dylib", b"__xctest",
                       b"__entitlements", b"__ents_der"):
            require(marker not in binary, "Unexpected pairing, development or entitlement marker")


def inspect_ipa(data, app, version, approved_nested=()):
    """Return build, supported OS and privacy strings from the actual payload."""
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        entries = archive.infolist()
        require(len(entries) <= 20000 and sum(i.file_size for i in entries) <= 1024**3,
                "IPA exceeds inspection limits")
        names = set()
        for item in entries:
            name = item.filename
            lower = name.casefold().rstrip("/")
            require(lower not in names and item.orig_filename == name, "Ambiguous IPA path")
            names.add(lower)
            require(name.startswith("Payload/") and "\\" not in name and
                    not set(lower.split("/")).intersection({"", ".", ".."}) and
                    not stat.S_ISLNK(item.external_attr >> 16), "Unexpected path in IPA")
            require(not any(s in lower for s in ("_codesignature", "stikpair", ".mobileprovision",
                    ".provisionprofile", ".debug.dylib", "__preview.dylib", ".xctest",
                    ".dsym/", ".p12", ".p8", ".mobiledevicepairing", ".devicepackage",
                    ".pem", ".pfx", ".pkcs12", ".privatekey", "pairingfile", "pairingrecord")),
                    "Unexpected signed, personal or development content")
            if item.is_dir():
                continue
            with archive.open(item) as stream:
                header = stream.read(4)
            if lower.endswith(".ipa") or header.startswith(b"PK\x03\x04"):
                require(lower.endswith(".ipa") and
                        hashlib.sha256(archive.read(item)).hexdigest() in approved_nested,
                        "Unapproved embedded archive")
        require(archive.testzip() is None, "Invalid IPA CRC")
        roots = [n[:-len("Info.plist")] for n in archive.namelist()
                 if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
        require(len(roots) == 1, "Expected one iOS app")
        root = roots[0]
        require(all(n == "Payload/" or (n.startswith(root) and n.count(".app/") == 1)
                    for n in archive.namelist()), "Unexpected second app or payload")
        extensions = [n[:-len("Info.plist")] for n in archive.namelist()
                      if n.endswith(".appex/Info.plist")]
        privacy = {}
        for base in [root] + sorted(extensions):
            info = plistlib.loads(archive.read(base + "Info.plist"))
            exe = info["CFBundleExecutable"]
            require(exe and "/" not in exe and info["CFBundleSupportedPlatforms"] == ["iPhoneOS"],
                    "Invalid iOS payload")
            unsigned_arm64(archive.read(base + exe), locsim=app["bundleIdentifier"] == "com.omega.locsim")
            for key, value in info.items():
                if "UsageDescription" in key:
                    require(isinstance(value, str) and value.strip(), "Invalid privacy description")
                    privacy.setdefault(key, value)
            if base == root:
                main = info
        require(main["CFBundlePackageType"] == "APPL" and
                main["CFBundleIdentifier"] == app["bundleIdentifier"] and
                (main.get("CFBundleDisplayName") or main.get("CFBundleName")) == app["name"] and
                main["CFBundleShortVersionString"] == version, "App identity or version mismatch")
        build, minimum = main["CFBundleVersion"], main["MinimumOSVersion"]
        for field in (build, minimum):
            require(isinstance(field, str) and re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", field),
                    "Invalid build or minimum OS")
        return build, minimum, dict(sorted(privacy.items()))
