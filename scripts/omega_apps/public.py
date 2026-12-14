"""Read-only, anonymous GitHub release inputs. No tokens, local IPA paths or uploads."""

import datetime
import hashlib
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request

from ipa import require

OWNER = "Omega-Omega-Omega"
HOST = f"{OWNER}/Omega-LocSim"
CANONICAL = f"https://raw.githubusercontent.com/{HOST}/main/omega-apps.json"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
HASH = r"[0-9a-f]{64}"
MAX_IPA = 256 * 1024**2
NAMES = {"omega-locsim": "omega-locsim-{version}-unsigned.ipa", "omega-store": "Omega-Store.ipa"}


def release_tag(slug, pin):
    version = pin["version"]
    require(re.fullmatch(VERSION, version), "Expected a stable X.Y.Z version")
    prefix = "v" if slug == "omega-locsim" else "omega-store-v"
    tag = pin.get("tag", prefix + version)
    prefixes = ("v",) if slug == "omega-locsim" else ("omega-store-v", "store-v", "v")
    require(tag in {p + version for p in prefixes}, "Unexpected release tag")
    return tag


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def github_url(url):
    parsed = urllib.parse.urlsplit(url)
    require(parsed.scheme == "https" and parsed.netloc in {
        "api.github.com", "github.com", "raw.githubusercontent.com",
        "release-assets.githubusercontent.com", "objects.githubusercontent.com"
    }, "Unexpected download host")


class GitHubRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        github_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch(url, limit=4 * 1024**2):
    github_url(url)
    request = urllib.request.Request(url, headers={"User-Agent": "Omega-Apps-source/1"})
    client = urllib.request.build_opener(GitHubRedirects)
    for attempt in range(3):
        try:
            with client.open(request, timeout=60) as response:
                require(response.status == 200, "Expected a complete HTTP 200 response")
                data = response.read(limit + 1)
                require(0 < len(data) <= limit, f"Unexpected response size for {url}")
                return data
        except (OSError, urllib.error.URLError) as exc:
            if attempt == 2 or (isinstance(exc, urllib.error.HTTPError) and exc.code < 500):
                raise ValueError(f"Cannot download {url}: {exc}") from exc
            time.sleep(2 ** attempt)


def api(repo, suffix=""):
    return json.loads(fetch(f"https://api.github.com/repos/{repo}{suffix}"))


def check_host():
    meta = api(HOST)
    require(meta["full_name"] == HOST and meta["private"] is False and
            meta["visibility"] == "public", "Repository must be public and match its owner")
    require(meta["default_branch"] == "main", "Recheck canonical source branch")


def asset(release, repo, name):
    hits = [a for a in release["assets"] if a["name"] == name]
    require(len(hits) == 1, f"Missing or ambiguous asset {name}")
    obj = hits[0]
    expected = f"https://github.com/{repo}/releases/download/{release['tag_name']}/{name}"
    require(obj["state"] == "uploaded" and obj["browser_download_url"] == expected,
            f"Unexpected URL or upload state for {name}")
    require(type(obj["size"]) is int and 0 < obj["size"] <= MAX_IPA and
            re.fullmatch(f"sha256:{HASH}", obj.get("digest") or ""),
            f"Missing GitHub size or SHA-256 for {name}")
    return obj


def download(obj, limit):
    require(obj["size"] <= limit, "Asset exceeds size limit")
    data = fetch(obj["browser_download_url"], obj["size"])
    require(len(data) == obj["size"] and "sha256:" + sha256(data) == obj["digest"],
            f"Downloaded bytes differ from GitHub metadata for {obj['name']}")
    return data


def release_pin(slug, candidate, release, *, reviewed):
    """Authenticate the public tag and checksum, without accepting the release for listing."""
    repo = HOST
    version = candidate["version"]
    tag = release_tag(slug, candidate)
    require(release["tag_name"] == tag and release["draft"] is False and
            release["prerelease"] is False and
            release["html_url"] == f"https://github.com/{repo}/releases/tag/{tag}",
            f"{tag} must be a published stable release of {repo}")
    datetime.datetime.strptime(release["published_at"], "%Y-%m-%dT%H:%M:%SZ")
    name = NAMES[slug].format(version=version)
    ipa = asset(release, repo, name)
    digest = ipa["digest"].split(":")[1]
    commit = api(repo, f"/commits/{tag}")["sha"]
    require(re.fullmatch(r"[0-9a-f]{40}", commit), "Expected a commit SHA")
    if reviewed:
        require(commit == candidate["commit"] and digest == candidate["sha256"],
                f"{tag} has changed since review. Check its commit and IPA digest.")
    # The first public release used SHA256SUMS.txt. New releases use one sidecar per IPA.
    filename = "SHA256SUMS.txt" if (slug, version) == ("omega-locsim", "3.3.2") else name + ".sha256"
    sidecar = download(asset(release, repo, filename), 4096).decode("ascii").strip()
    require(re.fullmatch(digest + r"[ \t]+\*?" + re.escape(name), sidecar),
            f"Checksum must identify exactly {name} and its SHA-256")
    return ipa, {**candidate, "commit": commit, "sha256": digest}


def discover(catalog):
    """Report exact public asset names, including the future Store. Never add new pins."""
    for page in range(1, 101):
        releases = api(HOST, f"/releases?per_page=100&page={page}")
        for release in releases:
            if release["draft"] or release["prerelease"]:
                continue
            tag = release["tag_name"]
            match = re.fullmatch(r"(?:omega-store-|store-)?v(" + VERSION + r")", tag)
            if not match:
                continue
            version = match[1]
            filenames = {a["name"] for a in release["assets"]}
            for slug, pattern in NAMES.items():
                if slug == "omega-locsim" and not tag.startswith("v"):
                    continue
                if pattern.format(version=version) not in filenames:
                    continue
                if any(release_tag(slug, p) == tag for p in catalog.get(slug, {}).get("releases", [])):
                    continue
                candidate = {"version": version, "tag": tag}
                _, proposed = release_pin(slug, candidate, release, reviewed=False)
                yield slug, proposed
        if len(releases) < 100:
            return
    raise ValueError("Too many releases to check in one discovery pass")
