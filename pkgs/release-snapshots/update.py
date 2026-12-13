#!/usr/bin/env python3

import argparse
import base64
import concurrent.futures
import functools
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any, Callable, TypeVar
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qsl, quote, urlencode, urljoin, urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen

GITHUB_API = "https://api.github.com/repos"
GITHUB_INITIAL_PAGE_SIZE = 30
GITHUB_PAGE_SIZE = 100
USER_AGENT = "nix-config-release-updater/1"
SHA256_DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")
GIT_SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
T = TypeVar("T")


@functools.cache
def github_token() -> str | None:
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        return token
    try:
        result = subprocess.run(
            ["gh", "auth", "token", "--hostname", "github.com"],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode == 0:
            token = result.stdout.strip()
            if token:
                return token
    except (FileNotFoundError, OSError):
        pass
    return None


def request_headers(url: str) -> dict[str, str]:
    headers = {"User-Agent": USER_AGENT}
    if url.startswith("https://api.github.com/"):
        headers["Accept"] = "application/vnd.github+json"
        headers["X-GitHub-Api-Version"] = "2022-11-28"
        token = github_token()
        if token:
            headers["Authorization"] = f"Bearer {token}"
    return headers


def fetch_bytes(url: str) -> bytes:
    try:
        with urlopen(Request(url, headers=request_headers(url)), timeout=120) as response:
            return response.read()
    except (HTTPError, URLError) as error:
        raise RuntimeError(f"failed to fetch {url}: {error}") from error


def fetch_json(url: str) -> Any:
    try:
        return json.loads(fetch_bytes(url))
    except json.JSONDecodeError as error:
        raise RuntimeError(f"invalid JSON from {url}: {error}") from error


def sha256_digest(url: str) -> str:
    digest = hashlib.sha256()
    try:
        with urlopen(Request(url, headers=request_headers(url)), timeout=120) as response:
            while chunk := response.read(1024 * 1024):
                digest.update(chunk)
    except (HTTPError, URLError) as error:
        raise RuntimeError(f"failed to hash {url}: {error}") from error
    return f"sha256:{digest.hexdigest()}"


def run_parallel(
    tasks: dict[str, Callable[[], T]],
    max_workers: int = 24,
) -> dict[str, T]:
    """Execute independent callables concurrently and propagate the first failure."""
    if not tasks:
        return {}
    github_token()
    results: dict[str, T] = {}
    executor = concurrent.futures.ThreadPoolExecutor(
        max_workers=min(max_workers, len(tasks))
    )
    futures = {executor.submit(fn): key for key, fn in tasks.items()}
    try:
        for future in concurrent.futures.as_completed(futures):
            results[futures[future]] = future.result()
    except BaseException:
        for pending in futures:
            pending.cancel()
        executor.shutdown(wait=True, cancel_futures=True)
        raise
    executor.shutdown(wait=True)
    return results


def _hash_assets_parallel(
    to_hash: list[tuple[int, str, str]],
) -> dict[int, dict[str, Any]]:
    """Compute sha256 digests for missing or uncached assets concurrently."""
    if not to_hash:
        return {}

    def hash_one(item: tuple[int, str, str]) -> dict[str, Any]:
        _, asset_name, asset_url = item
        print(f"hashing {asset_name}", file=sys.stderr)
        return {
            "browser_download_url": asset_url,
            "digest": sha256_digest(asset_url),
            "name": asset_name,
        }

    if len(to_hash) == 1:
        item = to_hash[0]
        return {item[0]: hash_one(item)}

    hashed = run_parallel(
        {str(item[0]): (lambda i=item: hash_one(i)) for item in to_hash},
        max_workers=len(to_hash),
    )
    return {index: hashed[str(index)] for index, _, _ in to_hash}


def select_assets(
    release: dict[str, Any],
    names: list[str],
    previous_release: dict[str, Any] | None = None,
) -> dict[str, Any]:
    assets = {asset["name"]: asset for asset in release.get("assets", [])}
    previous_assets = {
        asset["name"]: asset for asset in (previous_release or {}).get("assets", [])
    }
    selected: list[dict[str, Any] | None] = [None] * len(names)
    to_hash: list[tuple[int, str, str]] = []
    for index, name in enumerate(names):
        if name not in assets:
            raise RuntimeError(f"release {release.get('tag_name')} does not contain {name}")
        asset = assets[name]
        url = asset["browser_download_url"]
        digest = asset.get("digest")
        previous = previous_assets.get(name, {})
        if (
            (not isinstance(digest, str) or not digest.startswith("sha256:"))
            and previous.get("browser_download_url") == url
            and isinstance(previous.get("digest"), str)
            and previous["digest"].startswith("sha256:")
        ):
            digest = previous["digest"]
        if isinstance(digest, str) and digest.startswith("sha256:"):
            selected[index] = {
                "browser_download_url": url,
                "digest": digest,
                "name": name,
            }
        else:
            to_hash.append((index, name, url))

    for index, asset_entry in _hash_assets_parallel(to_hash).items():
        selected[index] = asset_entry

    return {
        "assets": [item for item in selected if item is not None],
        "draft": bool(release.get("draft", False)),
        "prerelease": bool(release.get("prerelease", False)),
        "tag_name": release["tag_name"],
    }


def _find_stable_release(
    releases: Any,
    repository: str,
    tag_prefix: str,
) -> dict[str, Any] | None:
    if not isinstance(releases, list):
        raise RuntimeError(f"invalid GitHub releases response for {repository}")
    for candidate in releases:
        if not isinstance(candidate, dict) or not isinstance(
            candidate.get("tag_name"), str
        ) or not isinstance(candidate.get("draft"), bool) or not isinstance(
            candidate.get("prerelease"), bool
        ):
            raise RuntimeError(f"invalid GitHub release metadata for {repository}")
        if candidate["draft"] or candidate["prerelease"]:
            continue
        if candidate["tag_name"].startswith(tag_prefix):
            return candidate
    return None


def github_latest_release(repository: str, tag_prefix: str) -> dict[str, Any]:
    first_page = fetch_json(
        f"{GITHUB_API}/{repository}/releases?per_page={GITHUB_INITIAL_PAGE_SIZE}&page=1"
    )
    release = _find_stable_release(first_page, repository, tag_prefix)
    if release is not None:
        return release
    if len(first_page) < GITHUB_INITIAL_PAGE_SIZE:
        raise RuntimeError(
            f"no stable GitHub release found for {repository} "
            f"with tag prefix {tag_prefix}"
        )

    page = 1
    while release is None:
        releases = fetch_json(
            f"{GITHUB_API}/{repository}/releases?per_page={GITHUB_PAGE_SIZE}&page={page}"
        )
        release = _find_stable_release(releases, repository, tag_prefix)
        if release is None:
            if len(releases) < GITHUB_PAGE_SIZE:
                raise RuntimeError(
                    f"no stable GitHub release found for {repository} "
                    f"with tag prefix {tag_prefix}"
                )
            page += 1
    return release


def github_latest(
    repository: str,
    tag_prefix: str,
    asset_names: Callable[[str], list[str]],
    previous_release: dict[str, Any] | None,
) -> dict[str, Any]:
    release = github_latest_release(repository, tag_prefix)
    version = release["tag_name"].removeprefix(tag_prefix)
    return select_assets(release, asset_names(version), previous_release)

def posthog_release(
    previous_releases: list[dict[str, Any]] | None,
) -> list[dict[str, Any]]:
    tag_prefix = "posthog-cli/v"
    page = 1
    release: dict[str, Any] | None = None
    while release is None:
        tags = fetch_json(
            f"{GITHUB_API}/PostHog/posthog/tags?per_page={GITHUB_PAGE_SIZE}&page={page}"
        )
        if not isinstance(tags, list):
            raise RuntimeError("invalid PostHog tags response")
        for tag in tags:
            if not isinstance(tag, dict) or not isinstance(tag.get("name"), str):
                raise RuntimeError("invalid PostHog tag metadata")
            tag_name = tag["name"]
            if not tag_name.startswith(tag_prefix):
                continue
            candidate = fetch_json(
                f"{GITHUB_API}/PostHog/posthog/releases/tags/{tag_name}"
            )
            if not isinstance(candidate, dict):
                raise RuntimeError(f"invalid release metadata for {tag_name}")
            if candidate.get("tag_name") != tag_name:
                raise RuntimeError(f"release lookup returned unexpected tag for {tag_name}")
            if not isinstance(candidate.get("draft"), bool) or not isinstance(
                candidate.get("prerelease"), bool
            ):
                raise RuntimeError(f"invalid release stability metadata for {tag_name}")
            if not candidate["draft"] and not candidate["prerelease"]:
                release = candidate
                break
        if release is None:
            if len(tags) < GITHUB_PAGE_SIZE:
                raise RuntimeError("no stable PostHog CLI release found")
            page += 1

    previous_release = previous_releases[0] if previous_releases else None
    return [
        select_assets(
            release,
            [
                "posthog-cli-aarch64-apple-darwin.tar.gz",
                "posthog-cli-x86_64-apple-darwin.tar.gz",
                "posthog-cli-aarch64-unknown-linux-gnu.tar.gz",
                "posthog-cli-x86_64-unknown-linux-gnu.tar.gz",
            ],
            previous_release,
        )
    ]


def npm_latest(package_name: str, include_dependencies: bool = False) -> dict[str, Any]:
    package = fetch_json(f"https://registry.npmjs.org/{quote(package_name, safe='')}/latest")
    dist = package.get("dist", {})
    if not isinstance(dist.get("tarball"), str) or not isinstance(dist.get("integrity"), str):
        raise RuntimeError(f"npm metadata for {package_name} has no tarball integrity")
    snapshot = {
        "dist": {
            "integrity": dist["integrity"],
            "tarball": dist["tarball"],
        },
        "version": package["version"],
    }
    if include_dependencies:
        snapshot["dependencies"] = package.get("dependencies", {})
    return snapshot


def beardrive_checksums() -> str:
    release = fetch_json(f"{GITHUB_API}/runbear-io/beardrive/releases/latest")
    assets = {
        asset["name"]: asset
        for asset in release.get("assets", [])
        if isinstance(asset.get("name"), str) and isinstance(asset.get("url"), str)
    }
    asset = assets.get("checksums.txt")
    if asset is None:
        raise RuntimeError("BearDrive latest release has no checksums.txt asset")

    headers = request_headers(asset["url"])
    headers["Accept"] = "application/octet-stream"
    try:
        with urlopen(Request(asset["url"], headers=headers), timeout=120) as response:
            text = response.read().decode("utf-8")
    except (HTTPError, URLError, UnicodeDecodeError) as error:
        raise RuntimeError(f"failed to fetch BearDrive checksums from GitHub API: {error}") from error

    lines = [line for line in text.splitlines() if line]
    pattern = re.compile(
        r"^[0-9a-f]{64}  beardrive_[0-9]+\.[0-9]+\.[0-9]+_(darwin|linux)_(amd64|arm64)\.tar\.gz$"
    )
    if len(lines) != 4 or any(pattern.fullmatch(line) is None for line in lines):
        raise RuntimeError("BearDrive checksums do not contain the four expected assets")
    return "\n".join(lines) + "\n"


def ntn_release(previous_release: dict[str, Any] | None = None) -> dict[str, Any]:
    # The Notion CLI's source repository is private, so its GitHub releases are
    # not readable. ntn.dev is what upstream's own installer downloads from: a
    # `latest.txt` version pointer plus per-target archives with `.sha256` files.
    # The result is shaped like a GitHub release so release-manifest.nix can
    # select an asset the same way as for every other binary here.
    base = "https://ntn.dev"
    tag = fetch_bytes(f"{base}/latest.txt").decode("utf-8").strip()
    if re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) is None:
        raise RuntimeError(f"unexpected ntn latest version: {tag!r}")
    previous_assets = (
        {
            asset["name"]: asset
            for asset in previous_release.get("assets", [])
            if isinstance(asset, dict) and isinstance(asset.get("name"), str)
        }
        if isinstance(previous_release, dict) and previous_release.get("tag_name") == tag
        else {}
    )
    targets = (
        "aarch64-apple-darwin",
        "aarch64-unknown-linux-musl",
        "x86_64-unknown-linux-musl",
    )
    assets_by_index: list[dict[str, Any] | None] = [None] * len(targets)
    to_fetch: list[tuple[int, str, str]] = []
    for index, target in enumerate(targets):
        name = f"ntn-{target}.tar.gz"
        url = f"{base}/releases/{tag}/{name}"
        prev = previous_assets.get(name, {})
        prev_digest = prev.get("digest")
        if (
            prev.get("browser_download_url") == url
            and isinstance(prev_digest, str)
            and SHA256_DIGEST_RE.fullmatch(prev_digest)
        ):
            assets_by_index[index] = {
                "browser_download_url": url,
                "digest": prev_digest,
                "name": name,
            }
        else:
            to_fetch.append((index, name, url))

    def fetch_checksum_asset(name: str, url: str) -> dict[str, Any]:
        checksum = fetch_bytes(f"{url}.sha256").decode("utf-8").split()
        if (
            len(checksum) != 2
            or checksum[1] != name
            or SHA256_HEX_RE.fullmatch(checksum[0]) is None
        ):
            raise RuntimeError(f"unexpected checksum file for {name}")
        return {
            "browser_download_url": url,
            "digest": f"sha256:{checksum[0]}",
            "name": name,
        }

    if len(to_fetch) == 1:
        index, name, url = to_fetch[0]
        assets_by_index[index] = fetch_checksum_asset(name, url)
    elif to_fetch:
        fetched = run_parallel(
            {
                str(idx): (lambda n=name, u=url: fetch_checksum_asset(n, u))
                for idx, name, url in to_fetch
            },
            max_workers=len(to_fetch),
        )
        for index, _, _ in to_fetch:
            assets_by_index[index] = fetched[str(index)]

    return {
        "assets": [asset for asset in assets_by_index if asset is not None],
        "draft": False,
        "prerelease": False,
        "tag_name": tag,
    }


def herdr_release(channel: str, package_prefix: str, targets: tuple[str, ...]) -> dict[str, Any]:
    # Herdr publishes signed release tarballs and SHA-256 digests through
    # releases.herdr.dev rather than GitHub Releases.
    manifest = fetch_json(f"https://releases.herdr.dev/{channel}/latest.json")
    if not isinstance(manifest, dict):
        raise RuntimeError(f"invalid {package_prefix} release manifest")
    version = manifest.get("version")
    manifest_targets = manifest.get("targets")
    if not isinstance(version, str) or re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is None:
        raise RuntimeError(f"unexpected {package_prefix} latest version: {version!r}")
    if not isinstance(manifest_targets, dict):
        raise RuntimeError(f"{package_prefix} manifest is missing targets")
    assets = []
    for target in targets:
        entry = manifest_targets.get(target)
        name = f"{package_prefix}-{target}.tar.gz"
        if not isinstance(entry, dict):
            raise RuntimeError(f"{package_prefix} manifest is missing target {target}")
        url = entry.get("url")
        sha256 = entry.get("sha256")
        if (
            not isinstance(url, str)
            or not url.endswith(f"/{version}/{name}")
            or not isinstance(sha256, str)
            or re.fullmatch(r"[0-9a-f]{64}", sha256) is None
        ):
            raise RuntimeError(f"unexpected {package_prefix} asset metadata for {target}")
        assets.append({"browser_download_url": url, "digest": f"sha256:{sha256}", "name": name})
    return {"assets": assets, "draft": False, "prerelease": False, "tag_name": f"v{version}"}


def grok_release(previous_release: dict[str, Any] | None = None) -> dict[str, Any]:
    # xAI publishes Grok Build at https://x.ai/cli rather than GitHub Releases.
    # `stable` is the version pointer. The installer prefers the zstd artifact.
    base = "https://x.ai/cli"
    version = fetch_bytes(f"{base}/stable").decode("utf-8").strip()
    if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9._]+)?", version) is None:
        raise RuntimeError(f"unexpected grok cli version: {version!r}")
    previous_assets = {
        asset["name"]: asset
        for asset in (previous_release or {}).get("assets", [])
        if isinstance(asset, dict) and isinstance(asset.get("name"), str)
    }
    targets = ("macos-aarch64", "linux-aarch64", "linux-x86_64")
    assets_by_index: list[dict[str, Any] | None] = [None] * len(targets)
    to_hash: list[tuple[int, str, str]] = []
    for index, target in enumerate(targets):
        name = f"grok-{target}.zst"
        url = f"{base}/grok-{version}-{target}.zst"
        prev = previous_assets.get(name, {})
        prev_digest = prev.get("digest")
        if (
            prev.get("browser_download_url") == url
            and isinstance(prev_digest, str)
            and SHA256_DIGEST_RE.fullmatch(prev_digest)
        ):
            assets_by_index[index] = {
                "browser_download_url": url,
                "digest": prev_digest,
                "name": name,
            }
        else:
            to_hash.append((index, name, url))

    for index, asset_entry in _hash_assets_parallel(to_hash).items():
        assets_by_index[index] = asset_entry

    return {
        "assets": [asset for asset in assets_by_index if asset is not None],
        "draft": False,
        "prerelease": False,
        "tag_name": f"v{version}",
    }


def snapshot_tasks(previous_releases: dict[str, Any]) -> dict[str, Callable[[], Any]]:
    def latest(
        key: str,
        repository: str,
        tag_prefix: str,
        asset_names: Callable[[str], list[str]],
    ) -> Callable[[], dict[str, Any]]:
        return lambda: github_latest(
            repository,
            tag_prefix,
            asset_names,
            previous_releases.get(key),
        )

    return {
        "argocd": latest(
            "argocd",
            "argoproj/argo-cd",
            "v",
            lambda _version: [
                "argocd-darwin-arm64",
                "argocd-linux-arm64",
                "argocd-linux-amd64",
            ],
        ),
        "axiom": latest(
            "axiom",
            "axiomhq/cli",
            "v",
            lambda version: [
                f"axiom_{version}_darwin_arm64.tar.gz",
                f"axiom_{version}_linux_arm64.tar.gz",
                f"axiom_{version}_linux_amd64.tar.gz",
            ],
        ),
        "bun": latest(
            "bun",
            "oven-sh/bun",
            "bun-v",
            lambda _version: [
                "bun-darwin-aarch64.zip",
                "bun-linux-aarch64.zip",
                "bun-linux-x64.zip",
            ],
        ),
        # camoufox follows the locked camofox-browser source; see
        # camoufox_release, which runs after the flake lock is updated.
        "deskpad": latest(
            "deskpad",
            "Stengo/DeskPad",
            "v",
            lambda _version: ["DeskPad.app.zip"],
        ),
        "displayplacer": latest(
            "displayplacer",
            "jakehilborn/displayplacer",
            "v",
            lambda version: [f"displayplacer-apple-v{version.replace('.', '')}"],
        ),
        "grok": lambda: grok_release(previous_releases.get("grok")),
        "herdrApp": lambda: herdr_release(
            "app",
            "herdr-app",
            (
                "linux-aarch64",
                "linux-x86_64",
            ),
        ),
        "herdrCore": lambda: herdr_release(
            "core",
            "herdr-core",
            (
                "macos-aarch64",
                "linux-aarch64",
                "linux-x86_64",
            ),
        ),
        "herdrKeep": latest(
            "herdrKeep",
            "isac322/herdr-keep",
            "v",
            lambda _version: [
                "herdr-keep-client.tar.gz",
                "herdr-keepd-macos-aarch64.tar.gz",
                "herdr-keepd-linux-aarch64.tar.gz",
                "herdr-keepd-linux-x86_64.tar.gz",
            ],
        ),
        "herdrVeil": latest(
            "herdrVeil",
            "isac322/herdr-veil",
            "v",
            lambda _version: [
                "herdr-veil-macos-aarch64.tar.gz",
                "herdr-veil-linux-aarch64.tar.gz",
                "herdr-veil-linux-x86_64.tar.gz",
            ],
        ),
        "joern": latest(
            "joern",
            "joernio/joern",
            "v",
            lambda _version: [
                "joern-cli-macos-arm64.zip",
                "joern-cli-linux-arm64.zip",
                "joern-cli-linux-x86_64.zip",
            ],
        ),
        "langfuse": lambda: npm_latest("langfuse-cli", include_dependencies=True),
        "ntn": lambda: ntn_release(previous_releases.get("ntn")),
        "omo": latest(
            "omo",
            "code-yeongyu/oh-my-openagent",
            "v",
            lambda _version: [
                "omo-darwin-arm64",
                "omo-linux-arm64",
                "omo-linux-x64",
            ],
        ),
        "omp": latest(
            "omp",
            "can1357/oh-my-pi",
            "v",
            lambda _version: [
                "omp-darwin-arm64",
                "omp-linux-musl-arm64",
                "omp-linux-musl-x64",
            ],
        ),
        "posthog": lambda: posthog_release(previous_releases.get("posthog")),
        "sentry": latest(
            "sentry",
            "getsentry/cli",
            "",
            lambda _version: [
                "sentry-darwin-arm64",
                "sentry-linux-arm64",
                "sentry-linux-x64",
            ],
        ),
        "slack": latest(
            "slack",
            "slackapi/slack-cli",
            "v",
            lambda version: [
                f"slack_cli_{version}_macOS_arm64.tar.gz",
                f"slack_cli_{version}_linux_arm64.tar.gz",
                f"slack_cli_{version}_linux_amd64.tar.gz",
            ],
        ),
        "supabase": latest(
            "supabase",
            "supabase/cli",
            "v",
            lambda version: [
                f"supabase_{version}_darwin_arm64.tar.gz",
                f"supabase_{version}_linux_arm64.tar.gz",
                f"supabase_{version}_linux_amd64.tar.gz",
            ],
        ),
        "vercelDarwinArm64": lambda: npm_latest("@vercel/vc-native-darwin-arm64"),
        "vercelLinuxArm64": lambda: npm_latest("@vercel/vc-native-linux-arm64"),
        "vercelLinuxX64": lambda: npm_latest("@vercel/vc-native-linux-x64"),
        "beardriveChecksums": beardrive_checksums,
    }


def build_snapshot(previous_snapshot: dict[str, Any] | None) -> dict[str, Any]:
    previous_releases = (previous_snapshot or {}).get("releaseManifests", {})
    results = run_parallel(snapshot_tasks(previous_releases))
    beardrive = results.pop("beardriveChecksums")
    return {
        "beardriveChecksums": beardrive,
        "releaseManifests": results,
        "schema": 1,
    }

# Root inputs whose own flake.lock must be replicated into this repository's
# lock graph. Their nested inputs are deliberately NOT `follows`-ed: the
# packages taken from these flakes are built against the exact revisions the
# parent pinned, which is what makes the store paths match the parent's binary
# cache (cache.numtide.com, FlakeHub). Nix's `github:` fetcher is disallowed in
# this repository, so every nested input is re-declared in flake.nix as an
# immutable `git+https` (or pinned tarball) URL inside the AUTOGENERATED block
# below the input. The declared URL here is the floating intent; the pinned
# revision is written into flake.nix by sync_parent_locks so the lock update
# cannot race a moving upstream HEAD.
PARENT_LOCK_INPUTS = {
    "llm-agents": "git+https://github.com/numtide/llm-agents.nix.git?shallow=1",
    "nix-homebrew": "git+https://github.com/zhaofengli/nix-homebrew.git?shallow=1",
    "determinate": "https://flakehub.com/f/DeterminateSystems/determinate/3",
}


def nix_json(*arguments: str) -> Any:
    result = subprocess.run(
        ["nix", *arguments],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(f"nix {' '.join(arguments)} failed: {result.stderr.strip()}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise RuntimeError(f"nix {' '.join(arguments)} returned invalid JSON") from error


def resolve_parent(name: str, url: str) -> dict[str, Any]:
    metadata = nix_json("flake", "metadata", "--json", "--no-write-lock-file", "--refresh", url)
    locked = metadata["locked"]
    parent_lock = metadata.get("locks")
    if not isinstance(parent_lock, dict) or parent_lock.get("root") not in parent_lock.get("nodes", {}):
        raise RuntimeError(f"{name}: upstream provides no usable flake lock graph")
    pin_url = input_override({"locked": locked})
    if pin_url is None:
        raise RuntimeError(f"{name}: parent cannot be pinned to a remote source")
    fetched = nix_json("flake", "prefetch", "--json", pin_url)
    if locked.get("narHash") and locked["narHash"] != fetched["hash"]:
        raise RuntimeError(f"{name}: resolved parent content changed while fetching")
    locked["narHash"] = fetched["hash"]
    return {"pin_url": pin_url, "lock": parent_lock, "locked": locked}


def input_override(node: dict[str, Any]) -> str | None:
    """Preserve source content while pinning every remote input immutably."""
    locked = node.get("locked") or {}
    kind = locked.get("type")
    if kind == "github":
        url = f"https://github.com/{locked['owner']}/{locked['repo']}.git"
    elif kind == "git":
        url = locked["url"].removeprefix("git+")
    elif kind == "file":
        return "file+" + locked["url"].removeprefix("file+")
    elif kind == "tarball":
        return locked["url"]
    elif kind == "path":
        return None
    else:
        raise RuntimeError(f"unsupported locked transport {kind!r} in parent lock")
    parsed = urlsplit(url)
    query = dict(parse_qsl(parsed.query))
    query.pop("ref", None)
    query["rev"] = locked["rev"]
    if parsed.hostname == "github.com":
        if not parsed.path.endswith(".git"):
            parsed = parsed._replace(path=parsed.path + ".git")
        query["shallow"] = "1"
    elif locked.get("shallow"):
        query["shallow"] = "1"
    for key in ("dir", "submodules", "lfs"):
        if key in locked:
            value = locked[key]
            query[key] = str(int(value)) if isinstance(value, bool) else str(value)
    return "git+" + urlunsplit(parsed._replace(query=urlencode(query)))


def nix_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False).replace("${", r"\${")


def parent_override_lines(name: str, parent: dict[str, Any]) -> list[str]:
    lines = [f'{name}.url = {nix_string(parent["pin_url"])};']
    nodes = parent["lock"]["nodes"]

    def walk(node_name: str, path: tuple[str, ...], active: frozenset[str]) -> None:
        if node_name in active:
            raise RuntimeError(f"{name}: cyclic non-follows input at {'/'.join(path)}")
        for input_name, edge in sorted(nodes[node_name].get("inputs", {}).items()):
            parts = (*path, input_name)
            attribute = name + "".join(".inputs." + nix_string(part) for part in parts)
            if isinstance(edge, list):
                target_path = "/".join((name, *edge))
                lines.append(f"{attribute}.follows = {nix_string(target_path)};")
                continue
            target = nodes[edge]
            url = input_override(target)
            if url is not None:
                lines.append(f"{attribute}.url = {nix_string(url)};")
                if target.get("flake") is False:
                    lines.append(f"{attribute}.flake = false;")
            walk(edge, parts, active | {node_name})

    walk(parent["lock"]["root"], (), frozenset())
    return lines


def splice_block(text: str, name: str, lines: list[str]) -> str:
    marker = f"AUTOGENERATED {name.upper()} INPUTS"
    pattern = re.compile(
        rf"^([ \t]*)# >>> {re.escape(marker)} <<<\n.*?^([ \t]*)# <<< {re.escape(marker)} <<<\n?",
        re.DOTALL | re.MULTILINE,
    )
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        raise RuntimeError(
            f"flake.nix must contain exactly one '# >>> {marker} <<<' block, found {len(matches)}"
        )
    indent = matches[0].group(1)
    body = [f"{indent}# >>> {marker} <<<"]
    body.append(f"{indent}# Generated by `nix run .#update-packages`; do not edit by hand.")
    body.extend(indent + line for line in lines)
    body.append(f"{indent}# <<< {marker} <<<")
    return pattern.sub(lambda _: "\n".join(body) + "\n", text, count=1)


def known_git_nar_hashes(existing_lock: dict[str, Any] | None) -> set[tuple[str, str]]:
    if not isinstance(existing_lock, dict):
        return set()
    nodes = existing_lock.get("nodes")
    if not isinstance(nodes, dict):
        return set()
    known: set[tuple[str, str]] = set()
    for node in nodes.values():
        if not isinstance(node, dict):
            continue
        locked = node.get("locked") or {}
        if locked.get("type") != "git":
            continue
        expected = locked.get("narHash")
        if not isinstance(expected, str) or not expected or not locked.get("rev"):
            continue
        url = locked.get("url", "")
        if urlsplit(url).hostname == "github.com":
            if not locked.get("shallow") or not url.endswith(".git"):
                continue
        pin_url = input_override({"locked": locked})
        if pin_url:
            known.add((pin_url, expected))
    return known


def verify_transport_content(
    parents: dict[str, Any],
    existing_lock: dict[str, Any] | None = None,
) -> None:
    """Check Git conversions against the hashes resolved in the upstream lock."""
    known = known_git_nar_hashes(existing_lock)
    to_verify: dict[tuple[str, str], str] = {}
    for name, parent in parents.items():
        for node in parent["lock"]["nodes"].values():
            locked = node.get("locked") or {}
            if locked.get("type") not in ("github", "git"):
                continue
            url = input_override(node)
            expected = locked.get("narHash")
            if not url or not expected:
                raise RuntimeError(f"{name}: Git input has no content hash")
            key = (url, expected)
            if key in known or key in to_verify:
                continue
            to_verify[key] = name

    if not to_verify:
        return

    def check_one(item: tuple[tuple[str, str], str]) -> None:
        (url, expected), name = item
        fetched = nix_json("flake", "prefetch", "--json", url)
        if fetched.get("hash") != expected:
            raise RuntimeError(f"{name}: Git transport changes source content for {url}")

    if len(to_verify) == 1:
        check_one(next(iter(to_verify.items())))
    else:
        run_parallel(
            {
                f"{key[0]}#{key[1]}": (lambda entry=(key, pname): check_one(entry))
                for key, pname in to_verify.items()
            },
            max_workers=len(to_verify),
        )


def sync_parent_locks(
    flake_path: Path,
    names: list[str] | None = None,
    existing_lock: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], bool]:
    target_names = list(PARENT_LOCK_INPUTS) if names is None else list(names)
    if not target_names:
        return {}, False
    if len(target_names) == 1:
        name = target_names[0]
        parents = {name: resolve_parent(name, PARENT_LOCK_INPUTS[name])}
    else:
        parents = run_parallel(
            {
                name: (lambda n=name, u=PARENT_LOCK_INPUTS[name]: resolve_parent(n, u))
                for name in target_names
            },
            max_workers=len(target_names),
        )
    verify_transport_content(parents, existing_lock=existing_lock)
    original = flake_path.read_text()
    text = original
    for name in target_names:
        text = splice_block(text, name, parent_override_lines(name, parents[name]))
    if text != original:
        atomic_write(flake_path, text.encode())
    return parents, text != original


def flake_lock_in_sync(repository: Path) -> bool:
    if not (repository / "flake.lock").is_file():
        return False
    result = subprocess.run(
        ["nix", "flake", "metadata", "--json", "--no-update-lock-file", str(repository)],
        capture_output=True,
        text=True,
        check=False,
    )
    return result.returncode == 0


def _clean_git_url(url: str) -> str:
    parsed = urlsplit(url.removeprefix("git+"))
    return urlunsplit(parsed._replace(query="", fragment=""))


def resolve_git_remote_ref(url: str, ref: str | None) -> tuple[str, str | None] | None:
    """Resolve a remote Git ref to (rev, head_symref) without updating the store."""
    repo_url = _clean_git_url(url)
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    if ref is None:
        cmd = ["git", "ls-remote", "--symref", repo_url, "HEAD"]
    elif ref.startswith("refs/"):
        cmd = ["git", "ls-remote", repo_url, ref]
    else:
        cmd = [
            "git",
            "ls-remote",
            "--heads",
            "--tags",
            repo_url,
            f"refs/heads/{ref}",
            f"refs/tags/{ref}",
        ]
    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None

    if ref is None:
        symref: str | None = None
        rev: str | None = None
        for line in result.stdout.splitlines():
            if line.startswith("ref:") and line.endswith("\tHEAD"):
                target = line[4:-5].strip()
                if target:
                    symref = target
                continue
            parts = line.split("\t", 1)
            if len(parts) == 2 and parts[1] == "HEAD" and GIT_SHA1_RE.fullmatch(parts[0]):
                rev = parts[0]
        return (rev, symref) if rev else None

    refs_map: dict[str, str] = {}
    for line in result.stdout.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2 and GIT_SHA1_RE.fullmatch(parts[0]):
            refs_map[parts[1]] = parts[0]

    if ref.startswith("refs/"):
        rev = refs_map.get(f"{ref}^{{}}") or refs_map.get(ref)
        return (rev, None) if rev else None

    head_rev = refs_map.get(f"refs/heads/{ref}")
    tag_rev = refs_map.get(f"refs/tags/{ref}^{{}}") or refs_map.get(f"refs/tags/{ref}")
    if head_rev and tag_rev:
        return None
    if head_rev:
        return head_rev, None
    if tag_rev:
        return tag_rev, None
    return None


class _NoRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req: Request, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        return None


def resolve_flakehub_pinned_url(url: str) -> str | None:
    opener = build_opener(_NoRedirectHandler)
    current = url
    for _ in range(5):
        request = Request(current, method="HEAD", headers={"User-Agent": USER_AGENT})
        try:
            with opener.open(request, timeout=30) as response:
                if response.status == 200 and "/f/pinned/" in current:
                    return current
                return None
        except HTTPError as error:
            try:
                if error.code in (301, 302, 303, 307, 308):
                    location = error.headers.get("Location") if error.headers else None
                    if not location:
                        return None
                    current = urljoin(current, location)
                    if "/f/pinned/" in current:
                        return current
                    continue
                return None
            finally:
                if error.fp is not None:
                    error.fp.close()
        except (URLError, OSError, TimeoutError):
            return None
    return None


def _probe_parent(url: str) -> Any:
    if url.startswith("git+"):
        parsed = urlsplit(url.removeprefix("git+"))
        query = dict(parse_qsl(parsed.query))
        return resolve_git_remote_ref(url, query.get("ref"))
    if url.startswith("https://flakehub.com/f/"):
        return resolve_flakehub_pinned_url(url)
    return None


def _node_violates_source_rules(node: dict[str, Any]) -> bool:
    for label in ("original", "locked"):
        source = node.get(label) or {}
        if source.get("type") == "github":
            return True
        if source.get("type") == "git" and urlsplit(source.get("url", "")).hostname == "github.com":
            if not source.get("shallow") or not source.get("url", "").endswith(".git"):
                return True
    return False


def has_floating_descendant(lock: dict[str, Any], node_name: str) -> bool:
    nodes = lock.get("nodes") or {}
    if node_name not in nodes:
        return True
    visited: set[str] = {node_name}
    stack: list[str] = []
    for edge in (nodes[node_name].get("inputs") or {}).values():
        if isinstance(edge, str):
            stack.append(edge)

    while stack:
        current = stack.pop()
        if current in visited:
            continue
        visited.add(current)
        node = nodes.get(current)
        if not isinstance(node, dict) or _node_violates_source_rules(node):
            return True
        original = node.get("original") or {}
        kind = original.get("type")
        if kind == "git":
            if not original.get("rev"):
                return True
        elif kind == "file":
            pass
        elif kind == "tarball":
            if "/f/pinned/" not in original.get("url", ""):
                return True
        else:
            return True
        for edge in (node.get("inputs") or {}).values():
            if isinstance(edge, str) and edge not in visited:
                stack.append(edge)
    return False


def _parent_needs_update(
    lock: dict[str, Any],
    nodes: dict[str, Any],
    root_inputs: dict[str, Any],
    name: str,
    parent_url: str,
    probe: Any,
) -> bool:
    edge = root_inputs.get(name)
    if not isinstance(edge, str) or edge not in nodes:
        return True
    node = nodes[edge]
    if _node_violates_source_rules(node) or has_floating_descendant(lock, edge) or probe is None:
        return True
    locked = node.get("locked") or {}
    if parent_url.startswith("git+"):
        parsed = urlsplit(parent_url.removeprefix("git+"))
        expected_repo_url = urlunsplit(parsed._replace(query="", fragment=""))
        expected_ref = dict(parse_qsl(parsed.query)).get("ref")
        remote_rev, remote_symref = probe
        locked_ref = locked.get("ref")
        return (
            locked.get("type") != "git"
            or locked.get("url") != expected_repo_url
            or locked.get("rev") != remote_rev
            or (expected_ref is None and bool(locked_ref) and remote_symref != locked_ref)
            or (
                expected_ref is not None
                and bool(locked_ref)
                and locked_ref.removeprefix("refs/heads/") != expected_ref.removeprefix("refs/heads/")
            )
        )
    if parent_url.startswith("https://flakehub.com/f/"):
        return locked.get("type") != "tarball" or locked.get("url") != probe
    return True


def _root_input_needs_update(
    lock: dict[str, Any],
    nodes: dict[str, Any],
    name: str,
    edge: str,
    probe: tuple[str, str | None] | None,
) -> bool:
    if edge not in nodes:
        return True
    node = nodes[edge]
    if _node_violates_source_rules(node) or has_floating_descendant(lock, edge):
        return True
    original = node.get("original") or {}
    locked = node.get("locked") or {}
    kind = original.get("type")
    if kind == "git":
        if original.get("rev"):
            return False
        if probe is None:
            return True
        remote_rev, remote_symref = probe
        locked_ref = locked.get("ref")
        return (
            locked.get("rev") != remote_rev
            or (original.get("ref") is None and bool(locked_ref) and remote_symref != locked_ref)
        )
    if kind == "file":
        return False
    if kind == "tarball":
        return "/f/pinned/" not in original.get("url", "")
    return True


def plan_flake_updates(
    lock: dict[str, Any] | None,
    lock_in_sync: bool,
    remote_probes: dict[str, tuple[str, str | None] | None],
    parent_probes: dict[str, Any],
) -> tuple[bool, list[str], list[str]]:
    """Determine which parent blocks and root inputs actually need updating."""
    all_parents = list(PARENT_LOCK_INPUTS)
    if (
        not lock_in_sync
        or not isinstance(lock, dict)
        or not isinstance(lock.get("nodes"), dict)
        or lock.get("root") not in lock["nodes"]
    ):
        return True, all_parents, []

    nodes = lock["nodes"]
    root_inputs = nodes[lock["root"]].get("inputs")
    if not isinstance(root_inputs, dict):
        return True, all_parents, []

    changed_parents = [
        name
        for name, parent_url in PARENT_LOCK_INPUTS.items()
        if _parent_needs_update(lock, nodes, root_inputs, name, parent_url, parent_probes.get(name))
    ]
    inputs_to_update = list(changed_parents)
    for name, edge in sorted(root_inputs.items()):
        if name in PARENT_LOCK_INPUTS or isinstance(edge, list):
            continue
        if not isinstance(edge, str) or _root_input_needs_update(
            lock, nodes, name, edge, remote_probes.get(name)
        ):
            inputs_to_update.append(name)

    return False, changed_parents, inputs_to_update


def resolve_edge(
    nodes: dict[str, Any], edge: Any, root: str = "root",
    seen: frozenset[tuple[str, ...]] = frozenset(),
) -> str:
    if isinstance(edge, str):
        if edge not in nodes:
            raise RuntimeError(f"lock references missing node {edge}")
        return edge
    if not isinstance(edge, list):
        raise RuntimeError(f"invalid lock edge {edge!r}")
    path = tuple(edge)
    if path in seen:
        raise RuntimeError(f"cyclic follows path {'/'.join(path)}")
    current = root
    for segment in path:
        target = nodes[current].get("inputs", {}).get(segment)
        if target is None:
            raise RuntimeError(f"unresolved follows path {'/'.join(path)}")
        current = resolve_edge(nodes, target, root, seen | {path})
    return current


def node_fingerprint(node: dict[str, Any]) -> tuple[Any, Any, Any]:
    locked = node.get("locked") or {}
    # URLs intentionally change when github inputs become Git inputs.
    return locked.get("rev"), locked.get("narHash"), node.get("flake", True)


def verify_lock_graph(lock: dict[str, Any], parents: dict[str, Any]) -> None:
    nodes = lock["nodes"]
    root = lock["root"]
    for name, node in nodes.items():
        for label in ("original", "locked"):
            source = node.get(label) or {}
            if source.get("type") == "github":
                raise RuntimeError(f"{name}: disallowed github fetcher in {label}")
            if source.get("type") == "git" and urlsplit(source.get("url", "")).hostname == "github.com":
                if not source.get("shallow") or not source["url"].endswith(".git"):
                    raise RuntimeError(f"{name}: GitHub Git input must use .git and shallow=1")

    for name, parent in parents.items():
        our_root = resolve_edge(nodes, nodes[root]["inputs"][name], root)
        if node_fingerprint({"locked": parent["locked"]}) != node_fingerprint(nodes[our_root]):
            raise RuntimeError(f"{name}: locked parent differs from the resolved source")
        parent_nodes = parent["lock"]["nodes"]
        parent_root = parent["lock"]["root"]
        compared: set[tuple[str, str]] = set()

        def compare(expected: str, actual: str) -> None:
            if (expected, actual) in compared:
                return
            compared.add((expected, actual))
            if expected != parent_root and node_fingerprint(parent_nodes[expected]) != node_fingerprint(nodes[actual]):
                raise RuntimeError(f"{name}: locked content of {actual} diverges from the parent lock")
            expected_inputs = parent_nodes[expected].get("inputs", {})
            actual_inputs = nodes[actual].get("inputs", {})
            if expected_inputs.keys() != actual_inputs.keys():
                raise RuntimeError(f"{name}: input names changed below {actual}")
            for input_name, edge in expected_inputs.items():
                ours = actual_inputs[input_name]
                if isinstance(edge, list) and ours != [name, *edge]:
                    raise RuntimeError(f"{name}: follows relationship changed for {input_name}")
                compare(
                    resolve_edge(parent_nodes, edge, parent_root),
                    resolve_edge(nodes, ours, root),
                )

        compare(parent_root, our_root)


def locked_github_source(lock: dict[str, Any], input_name: str) -> tuple[str, str, str]:
    nodes = lock["nodes"]
    edge = nodes[lock["root"]]["inputs"].get(input_name)
    if edge is None:
        raise RuntimeError(f"flake.lock has no {input_name} input")
    locked = nodes[resolve_edge(nodes, edge, lock["root"])]["locked"]
    match = re.fullmatch(r"https://github\.com/([^/]+)/([^/]+?)(?:\.git)?", locked.get("url", ""))
    if locked.get("type") != "git" or not match:
        raise RuntimeError(f"{input_name} must be a locked GitHub Git source")
    return match[1], match[2], locked["rev"]


def valid_camoufox_snapshot(release: dict[str, Any] | None) -> bool:
    if not isinstance(release, dict):
        return False
    tag_name = release.get("tag_name")
    if not isinstance(tag_name, str) or not tag_name.startswith("v") or len(tag_name) <= 1:
        return False
    version = tag_name.removeprefix("v")
    assets = release.get("assets")
    if not isinstance(assets, list):
        return False
    by_name = {
        asset["name"]: asset
        for asset in assets
        if isinstance(asset, dict) and isinstance(asset.get("name"), str)
    }
    for name in (
        f"camoufox-{version}-mac.arm64.zip",
        f"camoufox-{version}-lin.arm64.zip",
    ):
        asset = by_name.get(name)
        if asset is None:
            return False
        url = asset.get("browser_download_url")
        digest = asset.get("digest")
        if not isinstance(url, str) or not url:
            return False
        if not isinstance(digest, str) or not digest.startswith("sha256:") or len(digest) <= len("sha256:"):
            return False
    return True


def camoufox_release(lock: dict[str, Any], previous_release: dict[str, Any] | None) -> dict[str, Any]:
    """Select the Camoufox browser release the locked camofox-browser declares.

    camofox-browser's camoufox-js validates its fingerprint config against the
    browser's properties.json, so only the release upstream tests against
    launches. Tracking daijro/camoufox's latest release independently breaks
    the server whenever the two drift apart."""
    owner, repository, rev = locked_github_source(lock, "camofox-browser-source")
    url = f"https://raw.githubusercontent.com/{owner}/{repository}/{rev}/lib/camoufox-download.js"
    source = fetch_bytes(url).decode()
    match = re.search(r"""\bBUNDLED_CAMOUFOX_RELEASE\s*=\s*['"]([^'"]+)['"]""", source)
    if not match:
        raise RuntimeError(f"camofox-browser {rev} declares no BUNDLED_CAMOUFOX_RELEASE")
    version = match[1]
    try:
        release = fetch_json(f"{GITHUB_API}/daijro/camoufox/releases/tags/v{version}")
    except RuntimeError as error:
        if (
            isinstance(error.__cause__, HTTPError)
            and error.__cause__.code in (404, 410, 451)
            and valid_camoufox_snapshot(previous_release)
        ):
            assert previous_release is not None
            prev_tag = previous_release["tag_name"]
            suffix = "" if prev_tag == f"v{version}" else f" (camofox-browser declares v{version})"
            print(
                f"warning: daijro/camoufox returned HTTP {error.__cause__.code}; "
                f"keeping existing camoufox snapshot {prev_tag}{suffix}",
                file=sys.stderr,
            )
            return previous_release
        raise
    return select_assets(
        release,
        [f"camoufox-{version}-mac.arm64.zip", f"camoufox-{version}-lin.arm64.zip"],
        previous_release,
    )



def cf_release(
    repository: Path,
    previous_release: dict[str, Any] | None,
    latest_release: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Select cloudflare/cf's latest GitHub release tag and pnpm dependency hash."""
    release = (
        latest_release
        if latest_release is not None
        else github_latest_release("cloudflare/cf", "cf@")
    )
    tag_name = release["tag_name"]
    version = tag_name.removeprefix("cf@")
    if (
        previous_release
        and previous_release.get("tag_name") == tag_name
        and isinstance(previous_release.get("hash"), str)
        and previous_release["hash"].startswith("sha256-")
    ):
        src_hash = previous_release["hash"]
    else:
        print(f"prefetching {tag_name} source", file=sys.stderr)
        archive_url = f"https://github.com/cloudflare/cf/archive/refs/tags/{quote(tag_name, safe='')}.tar.gz"
        src_hash = nix_json(
            "store", "prefetch-file", "--unpack", "--name", "source", "--json", archive_url
        )["hash"]
    if (
        previous_release
        and previous_release.get("tag_name") == tag_name
        and previous_release.get("hash") == src_hash
        and isinstance(previous_release.get("pnpmDepsHash"), str)
        and previous_release["pnpmDepsHash"].startswith("sha256-")
    ):
        pnpm_deps_hash = previous_release["pnpmDepsHash"]
    else:
        print(f"hashing {tag_name} pnpmDeps", file=sys.stderr)
        expr = f"""
        let
          flake = builtins.getFlake (toString {nix_string(str(repository))});
          pkgs = flake.inputs.nixpkgs.legacyPackages.${{builtins.currentSystem}};
          cf = pkgs.cf.overrideAttrs (finalAttrs: prevAttrs: {{
            version = {nix_string(version)};
            __intentionallyOverridingVersion = true;
            src = prevAttrs.src.override {{
              tag = {nix_string(tag_name)};
              hash = {nix_string(src_hash)};
            }};
            pnpmDeps = prevAttrs.pnpmDeps.override {{
              inherit (finalAttrs) version src;
              hash = pkgs.lib.fakeHash;
            }};
          }});
        in cf.pnpmDeps
        """
        result = subprocess.run(
            ["nix", "build", "--no-link", "--impure", "--expr", expr],
            capture_output=True,
            text=True,
            check=False,
        )
        match = re.search(r"\bgot:\s+(sha256-[A-Za-z0-9+/=]+)", result.stderr)
        if not match:
            raise RuntimeError(
                f"failed to compute pnpmDepsHash for {tag_name}: {result.stderr.strip()}"
            )
        pnpm_deps_hash = match.group(1)
    return {
        "draft": bool(release.get("draft", False)),
        "hash": src_hash,
        "pnpmDepsHash": pnpm_deps_hash,
        "prerelease": bool(release.get("prerelease", False)),
        "tag_name": tag_name,
        "version": version,
    }

def npm_source_overrides(lock: dict[str, Any], previous: dict[str, Any]) -> dict[str, Any]:
    owner, repository, rev = locked_github_source(lock, "pi-codegraph-source")
    package_lock = fetch_json(
        f"https://raw.githubusercontent.com/{owner}/{repository}/{rev}/package-lock.json"
    )
    if not isinstance(package_lock.get("packages"), dict):
        raise RuntimeError("pi-codegraph package-lock.json has no packages map")
    previous_overrides = previous.get("piCodegraph", {})
    overrides: dict[str, Any] = {}
    for path, entry in sorted(package_lock["packages"].items()):
        if entry.get("integrity") is not None:
            continue
        resolved = entry.get("resolved") or ""
        if not resolved.startswith(("https://", "http://")):
            continue
        version = entry.get("version")
        if not version:
            raise RuntimeError(f"pi-codegraph: missing version for unhashed package {path}")
        reused = previous_overrides.get(path, {})
        if (
            reused.get("version") == version
            and reused.get("resolved") == resolved
            and re.fullmatch(r"sha512-[A-Za-z0-9+/]{86}==", reused.get("integrity", ""))
        ):
            overrides[path] = reused
            continue
        digest = hashlib.sha512()
        with urlopen(Request(resolved, headers=request_headers(resolved)), timeout=60) as response:
            for block in iter(lambda: response.read(1024 * 1024), b""):
                digest.update(block)
        overrides[path] = {
            "version": version,
            "resolved": resolved,
            "integrity": "sha512-" + base64.b64encode(digest.digest()).decode(),
        }
    return {"piCodegraph": overrides}


def determinate_nixd_up_to_date() -> tuple[bool, str | None]:
    """Check whether Determinate Nix is already at the latest version without sudo."""
    binary = "/usr/local/bin/determinate-nixd"
    try:
        result = subprocess.run(
            [binary, "version"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False, None
    if result.returncode != 0:
        return False, None
    daemon_match = re.search(r"^Determinate Nixd daemon version:\s*(\S+)", result.stdout, re.MULTILINE)
    client_match = re.search(r"^Determinate Nixd client version:\s*(\S+)", result.stdout, re.MULTILINE)
    if (
        daemon_match
        and client_match
        and daemon_match.group(1) == client_match.group(1)
        and "You are running the latest version of Determinate Nix." in result.stdout
    ):
        return True, daemon_match.group(1)
    return False, None


def upgrade_determinate_nixd() -> None:
    """Upgrade the external Nix installation. Runs after the source transaction
    commits: it restarts the Nix daemon, so no nix subprocess may be in flight."""
    binary = "/usr/local/bin/determinate-nixd"
    command = [binary, "upgrade", "--version", "stable"]
    if os.geteuid() != 0:
        command.insert(0, "sudo")
    print("upgrading Determinate Nix installation (daemon restarts)")
    result = subprocess.run(command, check=False)
    if result.returncode != 0:
        raise RuntimeError(
            "determinate-nixd upgrade failed; the source transaction above "
            "committed successfully and was NOT rolled back"
        )


def atomic_write(path: Path, content: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "wb") as file:
            file.write(content)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def restore(path: Path, content: bytes | None) -> None:
    if content is None:
        path.unlink(missing_ok=True)
    else:
        atomic_write(path, content)


def find_repository(start: Path) -> Path:
    for candidate in (start, *start.parents):
        if (candidate / "flake.nix").is_file() and (candidate / "pkgs").is_dir():
            return candidate
    raise RuntimeError(f"no nix-config repository found above {start}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Refresh managed package sources; then upgrade bootstrap Nix on macOS."
    )
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--snapshot-only", action="store_true", help=argparse.SUPPRESS)
    arguments = parser.parse_args()
    bootstrap = sys.platform == "darwin" and not arguments.snapshot_only
    if bootstrap and not os.access("/usr/local/bin/determinate-nixd", os.X_OK):
        raise RuntimeError("Determinate Nix must be installed before running update-packages on macOS")

    repository = find_repository(arguments.repo.resolve())
    snapshot_path = repository / "pkgs" / "release-snapshots.json"
    lock_path = repository / "flake.lock"
    flake_path = repository / "flake.nix"
    previous = {
        path: path.read_bytes() if path.exists() else None
        for path in (snapshot_path, lock_path, flake_path)
    }
    previous_data = json.loads(previous[snapshot_path]) if previous[snapshot_path] else {}
    previous_releases = previous_data.get("releaseManifests", {})
    existing_lock = json.loads(previous[lock_path]) if previous[lock_path] else None

    def try_locked_source(input_name: str) -> tuple[str, str, str] | None:
        if not isinstance(existing_lock, dict):
            return None
        try:
            return locked_github_source(existing_lock, input_name)
        except (KeyError, RuntimeError, TypeError):
            return None

    spec_camo_source = try_locked_source("camofox-browser-source")
    spec_pi_source = try_locked_source("pi-codegraph-source")

    def speculative(fn: Callable[[], T]) -> tuple[T | None, BaseException | None]:
        try:
            return fn(), None
        except BaseException as error:
            return None, error

    try:
        github_token()
        phase1_tasks: dict[str, Callable[[], Any]] = {
            f"snapshot:{key}": fn for key, fn in snapshot_tasks(previous_releases).items()
        }
        phase1_tasks["cf_latest"] = lambda: github_latest_release("cloudflare/cf", "cf@")

        if spec_camo_source is not None and existing_lock is not None:
            if arguments.snapshot_only:
                phase1_tasks["spec_camoufox"] = lambda: camoufox_release(
                    existing_lock, previous_releases.get("camoufox")
                )
            else:
                phase1_tasks["spec_camoufox"] = lambda: speculative(
                    lambda: camoufox_release(existing_lock, previous_releases.get("camoufox"))
                )
        if spec_pi_source is not None and existing_lock is not None:
            if arguments.snapshot_only:
                phase1_tasks["spec_npm_overrides"] = lambda: npm_source_overrides(
                    existing_lock, previous_data.get("npmSourceOverrides", {})
                )
            else:
                phase1_tasks["spec_npm_overrides"] = lambda: speculative(
                    lambda: npm_source_overrides(
                        existing_lock, previous_data.get("npmSourceOverrides", {})
                    )
                )

        remote_probe_names: list[str] = []
        if not arguments.snapshot_only:
            phase1_tasks["lock_in_sync"] = lambda: flake_lock_in_sync(repository)
            for name, url in PARENT_LOCK_INPUTS.items():
                phase1_tasks[f"parent:{name}"] = lambda u=url: _probe_parent(u)
            if (
                isinstance(existing_lock, dict)
                and isinstance(existing_lock.get("nodes"), dict)
                and existing_lock.get("root") in existing_lock["nodes"]
            ):
                nodes = existing_lock["nodes"]
                root_inputs = nodes[existing_lock["root"]].get("inputs") or {}
                if isinstance(root_inputs, dict):
                    for name, edge in root_inputs.items():
                        if name in PARENT_LOCK_INPUTS or not isinstance(edge, str) or edge not in nodes:
                            continue
                        orig = nodes[edge].get("original") or {}
                        if orig.get("type") == "git" and not orig.get("rev"):
                            remote_probe_names.append(name)
                            phase1_tasks[f"remote:{name}"] = (
                                lambda u=orig["url"], rf=orig.get("ref"): resolve_git_remote_ref(u, rf)
                            )
        if bootstrap:
            phase1_tasks["nixd_status"] = determinate_nixd_up_to_date

        phase1 = run_parallel(phase1_tasks)
        snapshot_manifests = {
            key.removeprefix("snapshot:"): value
            for key, value in phase1.items()
            if key.startswith("snapshot:") and key != "snapshot:beardriveChecksums"
        }
        snapshot: dict[str, Any] = {
            "beardriveChecksums": phase1["snapshot:beardriveChecksums"],
            "releaseManifests": snapshot_manifests,
            "schema": 1,
        }

        parents: dict[str, Any] = {}
        full_update = False
        changed_parents: list[str] = []
        if not arguments.snapshot_only:
            remote_probes = {name: phase1[f"remote:{name}"] for name in remote_probe_names}
            parent_probes = {name: phase1[f"parent:{name}"] for name in PARENT_LOCK_INPUTS}
            full_update, changed_parents, inputs_to_update = plan_flake_updates(
                existing_lock,
                phase1["lock_in_sync"],
                remote_probes,
                parent_probes,
            )
            if changed_parents:
                parents, _ = sync_parent_locks(
                    flake_path,
                    names=changed_parents,
                    existing_lock=existing_lock,
                )
            if full_update:
                subprocess.run(["nix", "flake", "update"], cwd=repository, check=True)
            elif inputs_to_update:
                subprocess.run(
                    ["nix", "flake", "update", *inputs_to_update],
                    cwd=repository,
                    check=True,
                )

        lock = json.loads(lock_path.read_bytes())
        verify_lock_graph(lock, parents)

        if arguments.snapshot_only and "spec_camoufox" in phase1:
            snapshot["releaseManifests"]["camoufox"] = phase1["spec_camoufox"]
        elif (
            "spec_camoufox" in phase1
            and locked_github_source(lock, "camofox-browser-source") == spec_camo_source
        ):
            camo_value, camo_error = phase1["spec_camoufox"]
            if camo_error is not None:
                raise camo_error
            snapshot["releaseManifests"]["camoufox"] = camo_value
        else:
            snapshot["releaseManifests"]["camoufox"] = camoufox_release(
                lock, previous_releases.get("camoufox")
            )

        snapshot["releaseManifests"]["cf"] = cf_release(
            repository,
            previous_releases.get("cf"),
            latest_release=phase1["cf_latest"],
        )

        if arguments.snapshot_only and "spec_npm_overrides" in phase1:
            snapshot["npmSourceOverrides"] = phase1["spec_npm_overrides"]
        elif (
            "spec_npm_overrides" in phase1
            and locked_github_source(lock, "pi-codegraph-source") == spec_pi_source
        ):
            pi_value, pi_error = phase1["spec_npm_overrides"]
            if pi_error is not None:
                raise pi_error
            snapshot["npmSourceOverrides"] = pi_value
        else:
            snapshot["npmSourceOverrides"] = npm_source_overrides(
                lock, previous_data.get("npmSourceOverrides", {})
            )

        serialized = (json.dumps(snapshot, indent=2, sort_keys=True) + "\n").encode()
        if serialized != previous[snapshot_path]:
            atomic_write(snapshot_path, serialized)
        print("source update completed" if not arguments.snapshot_only else "release snapshots updated; flake inputs unchanged")
    except BaseException:
        for path, content in previous.items():
            restore(path, content)
        raise

    for name, manifest in sorted(snapshot["releaseManifests"].items()):
        release = manifest[0] if isinstance(manifest, list) else manifest
        print(f"{name}: {release.get('version') or release.get('tag_name')}")
    print(f"beardrive: {snapshot['beardriveChecksums'].split('_', 2)[1]}")
    if bootstrap:
        nixd_up_to_date, nixd_version = phase1["nixd_status"]
        if nixd_up_to_date and not full_update and "determinate" not in changed_parents:
            print(f"Determinate Nix is already up to date ({nixd_version})")
        else:
            upgrade_determinate_nixd()
    print("Run the target host's switch to install the updated packages and managed apps.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
