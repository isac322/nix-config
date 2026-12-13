#!/usr/bin/env python3
"""Unit tests for camoufox fallback handling in pkgs/release-snapshots/update.py."""
import contextlib
from email.message import Message
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch
from urllib.error import HTTPError, URLError

sys.dont_write_bytecode = True

UPDATE_PATH = Path(__file__).resolve().with_name("update.py")
spec = importlib.util.spec_from_file_location("release_snapshots_update", UPDATE_PATH)
assert spec and spec.loader
update = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = update
spec.loader.exec_module(update)

FAKE_LOCK = {
    "root": "root",
    "nodes": {
        "root": {"inputs": {"camofox-browser-source": "camofox-browser-source"}},
        "camofox-browser-source": {
            "locked": {
                "type": "git",
                "url": "https://github.com/jo-inc/camofox-browser.git",
                "rev": "31376c27db94204ffdc635ae71a7f61328e91a5e",
            }
        },
    },
}

PREVIOUS_SNAPSHOT = {
    "assets": [
        {
            "browser_download_url": "https://github.com/daijro/camoufox/releases/download/v152.0.4-beta.30/camoufox-152.0.4-beta.30-mac.arm64.zip",
            "digest": "sha256:3b43e766574f286a6a63296cf58b660b7a3120952086c869b4df4c9a71604bc3",
            "name": "camoufox-152.0.4-beta.30-mac.arm64.zip",
        },
        {
            "browser_download_url": "https://github.com/daijro/camoufox/releases/download/v152.0.4-beta.30/camoufox-152.0.4-beta.30-lin.arm64.zip",
            "digest": "sha256:60447260af8bebdb0ec3f2aa72f687b879e5598367303de2e3fdbc7a5be8c124",
            "name": "camoufox-152.0.4-beta.30-lin.arm64.zip",
        },
    ],
    "draft": False,
    "prerelease": False,
    "tag_name": "v152.0.4-beta.30",
}


class FakeResponse:
    def __init__(self, body: bytes):
        self._body = body

    def read(self) -> bytes:
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


def make_urlopen(download_js: bytes, api_handler):
    def fake_urlopen(req, timeout=120):
        url = req.full_url if hasattr(req, "full_url") else str(req)
        if url.endswith("/lib/camoufox-download.js"):
            return FakeResponse(download_js)
        return api_handler(url)

    return fake_urlopen


def http_error(url: str, code: int, msg: str = "error") -> HTTPError:
    return HTTPError(url, code, msg, Message(), None)


def call_with_mock(download_js: bytes, api_handler, previous):
    stderr = io.StringIO()
    with (
        patch.object(update, "github_token", return_value=None),
        patch.object(update, "urlopen", side_effect=make_urlopen(download_js, api_handler)),
        contextlib.redirect_stderr(stderr),
    ):
        result = update.camoufox_release(FAKE_LOCK, previous)
    return result, stderr.getvalue()


def assert_raises_runtime(download_js: bytes, api_handler, previous):
    try:
        call_with_mock(download_js, api_handler, previous)
    except RuntimeError as exc:
        return exc
    raise AssertionError("expected RuntimeError, but call succeeded")


# 1. HTTP 404 with matching previous snapshot -> keep previous + warn to stderr
js_same = b"export const BUNDLED_CAMOUFOX_RELEASE = '152.0.4-beta.30';\n"
res, err = call_with_mock(
    js_same,
    lambda url: (_ for _ in ()).throw(http_error(url, 404, "Not Found")),
    PREVIOUS_SNAPSHOT,
)
assert res == PREVIOUS_SNAPSHOT, res
assert "warning: daijro/camoufox returned HTTP 404; keeping existing camoufox snapshot v152.0.4-beta.30" in err, err
assert "declares" not in err, err

# 2. HTTP 410 and HTTP 451 with bumped bundled version -> warn with declared version + keep previous
js_newer = b"export const BUNDLED_CAMOUFOX_RELEASE = '153.0.0-beta.1';\n"
for code in (410, 451):
    res, err = call_with_mock(
        js_newer,
        lambda url, c=code: (_ for _ in ()).throw(http_error(url, c, "Gone")),
        PREVIOUS_SNAPSHOT,
    )
    assert res == PREVIOUS_SNAPSHOT, (code, res)
    assert (
        f"warning: daijro/camoufox returned HTTP {code}; keeping existing camoufox snapshot "
        f"v152.0.4-beta.30 (camofox-browser declares v153.0.0-beta.1)"
    ) in err, (code, err)

# 3. Transient server/network errors (HTTP 500, HTTP 429, URLError) must still fail fast
for exc_factory in (
    lambda url: http_error(url, 500, "Internal Server Error"),
    lambda url: http_error(url, 429, "Too Many Requests"),
    lambda _url: URLError("dns temporary failure"),
):
    assert_raises_runtime(
        js_same,
        lambda url, mk=exc_factory: (_ for _ in ()).throw(mk(url)),
        PREVIOUS_SNAPSHOT,
    )

# 4. Missing or incomplete previous snapshot on 404 must still fail instead of returning broken data
bad_digest_prev = {
    **PREVIOUS_SNAPSHOT,
    "assets": [
        PREVIOUS_SNAPSHOT["assets"][0],
        {**PREVIOUS_SNAPSHOT["assets"][1], "digest": "sha256:"},
    ],
}
missing_asset_prev = {**PREVIOUS_SNAPSHOT, "assets": [PREVIOUS_SNAPSHOT["assets"][0]]}
empty_url_prev = {
    **PREVIOUS_SNAPSHOT,
    "assets": [{**PREVIOUS_SNAPSHOT["assets"][0], "browser_download_url": ""}, PREVIOUS_SNAPSHOT["assets"][1]],
}
for bad_prev in (None, {}, missing_asset_prev, bad_digest_prev, empty_url_prev):
    assert_raises_runtime(
        js_same,
        lambda url: (_ for _ in ()).throw(http_error(url, 404, "Not Found")),
        bad_prev,
    )

# 5. Upstream HTTP 200 recovery resumes normal manifest refresh
new_release_payload = {
    "tag_name": "v153.0.0-beta.1",
    "draft": False,
    "prerelease": False,
    "assets": [
        {
            "name": "camoufox-153.0.0-beta.1-mac.arm64.zip",
            "browser_download_url": "https://example.test/camoufox-153.0.0-beta.1-mac.arm64.zip",
            "digest": "sha256:" + "a" * 64,
        },
        {
            "name": "camoufox-153.0.0-beta.1-lin.arm64.zip",
            "browser_download_url": "https://example.test/camoufox-153.0.0-beta.1-lin.arm64.zip",
            "digest": "sha256:" + "b" * 64,
        },
    ],
}
res_ok, err_ok = call_with_mock(
    js_newer,
    lambda _url: FakeResponse(json.dumps(new_release_payload).encode()),
    PREVIOUS_SNAPSHOT,
)
assert res_ok["tag_name"] == "v153.0.0-beta.1", res_ok
assert [a["name"] for a in res_ok["assets"]] == [
    "camoufox-153.0.0-beta.1-mac.arm64.zip",
    "camoufox-153.0.0-beta.1-lin.arm64.zip",
], res_ok
assert err_ok == "", err_ok

# 6. Missing BUNDLED_CAMOUFOX_RELEASE constant in camofox-download.js fails explicitly
assert_raises_runtime(
    b"// no release declared\n",
    lambda _url: FakeResponse(b"{}"),
    PREVIOUS_SNAPSHOT,
)

# grok_release follows the stable pointer and the installer's zstd artifact names.
with patch.object(update, "fetch_bytes", return_value=b"1.0.106\n"), patch.object(
    update, "sha256_digest", return_value="sha256:" + "a" * 64
) as digest:
    grok_manifest = update.grok_release()
assert grok_manifest["tag_name"] == "v1.0.106", grok_manifest
assert [asset["name"] for asset in grok_manifest["assets"]] == [
    "grok-macos-aarch64.zst",
    "grok-linux-aarch64.zst",
    "grok-linux-x86_64.zst",
], grok_manifest
assert grok_manifest["assets"][0]["browser_download_url"] == "https://x.ai/cli/grok-1.0.106-macos-aarch64.zst"
assert digest.call_args_list[0].args == ("https://x.ai/cli/grok-1.0.106-macos-aarch64.zst",)
with patch.object(update, "fetch_bytes", return_value=b"stable\n"):
    try:
        update.grok_release()
    except RuntimeError as error:
        assert "unexpected grok cli version" in str(error), error
    else:
        raise AssertionError("grok_release accepted a non-version pointer")

# 7. grok_release reuses matching previous digests and rehashes only missing/changed assets.
with patch.object(update, "fetch_bytes", return_value=b"1.0.106\n"), patch.object(
    update, "sha256_digest", side_effect=AssertionError("should not rehash cached grok assets")
):
    reused_grok = update.grok_release(grok_manifest)
assert reused_grok == grok_manifest, reused_grok

bad_grok_prev = {
    **grok_manifest,
    "assets": [
        grok_manifest["assets"][0],
        {**grok_manifest["assets"][1], "digest": "sha256:not-hex"},
        grok_manifest["assets"][2],
    ],
}
with patch.object(update, "fetch_bytes", return_value=b"1.0.106\n"), patch.object(
    update, "sha256_digest", return_value="sha256:" + "b" * 64
) as rehash_mock:
    repaired_grok = update.grok_release(bad_grok_prev)
assert rehash_mock.call_count == 1
assert rehash_mock.call_args.args == ("https://x.ai/cli/grok-1.0.106-linux-aarch64.zst",)
assert repaired_grok["assets"][1]["digest"] == "sha256:" + "b" * 64

# 8. ntn_release reuses matching previous snapshot and fetches .sha256 files on tag change.
ntn_prev = {
    "assets": [
        {
            "browser_download_url": f"https://ntn.dev/releases/v0.23.38/ntn-{t}.tar.gz",
            "digest": "sha256:" + ("c" * 64),
            "name": f"ntn-{t}.tar.gz",
        }
        for t in ("aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl")
    ],
    "draft": False,
    "prerelease": False,
    "tag_name": "v0.23.38",
}
with patch.object(update, "fetch_bytes", return_value=b"v0.23.38\n") as ntn_fetch:
    reused_ntn = update.ntn_release(ntn_prev)
assert reused_ntn == ntn_prev
assert ntn_fetch.call_count == 1

def ntn_fetch_new(url: str) -> bytes:
    if url.endswith("/latest.txt"):
        return b"v0.24.0\n"
    name = url.rsplit("/", 1)[-1].removesuffix(".sha256")
    return f"{'d' * 64}  {name}\n".encode()

with patch.object(update, "fetch_bytes", side_effect=ntn_fetch_new) as ntn_new_fetch:
    updated_ntn = update.ntn_release(ntn_prev)
assert updated_ntn["tag_name"] == "v0.24.0"
assert ntn_new_fetch.call_count == 4
assert all(a["digest"] == "sha256:" + ("d" * 64) for a in updated_ntn["assets"])

# 9. github_latest_release uses per_page=30 fast path and falls back to per_page=100 without gaps.
calls_fast = []
def fetch_fast(url: str):
    calls_fast.append(url)
    return [{"tag_name": "v2.0.0", "draft": False, "prerelease": False}]

with patch.object(update, "fetch_json", side_effect=fetch_fast):
    assert update.github_latest_release("org/repo", "v")["tag_name"] == "v2.0.0"
assert calls_fast == ["https://api.github.com/repos/org/repo/releases?per_page=30&page=1"]

calls_fallback = []
def fetch_fallback(url: str):
    calls_fallback.append(url)
    if "per_page=30" in url:
        return [{"tag_name": f"v1.0.0-rc.{i}", "draft": False, "prerelease": True} for i in range(30)]
    return [
        *[{"tag_name": f"v1.0.0-rc.{i}", "draft": False, "prerelease": True} for i in range(30)],
        {"tag_name": "v1.0.0", "draft": False, "prerelease": False},
    ]

with patch.object(update, "fetch_json", side_effect=fetch_fallback):
    assert update.github_latest_release("org/repo", "v")["tag_name"] == "v1.0.0"
assert calls_fallback == [
    "https://api.github.com/repos/org/repo/releases?per_page=30&page=1",
    "https://api.github.com/repos/org/repo/releases?per_page=100&page=1",
]

with patch.object(update, "fetch_json", return_value=[{"tag_name": "v1.0.0-rc.1", "draft": False, "prerelease": True}]):
    try:
        update.github_latest_release("org/repo", "v")
    except RuntimeError as error:
        assert "no stable GitHub release found" in str(error)
    else:
        raise AssertionError("expected RuntimeError when <30 releases and none match")

# 10. resolve_git_remote_ref handles symref HEAD, branch, lightweight/annotated tags, ambiguity, and failures.
sha_a = "a" * 40
sha_b = "b" * 40
sha_c = "c" * 40

def mock_git(stdout: str, returncode: int = 0):
    return patch.object(
        update.subprocess,
        "run",
        return_value=subprocess.CompletedProcess(["git"], returncode, stdout, ""),
    )

with mock_git(f"ref: refs/heads/main\tHEAD\n{sha_a}\tHEAD\n"):
    assert update.resolve_git_remote_ref("git+https://github.com/a/b.git?shallow=1", None) == (sha_a, "refs/heads/main")
with mock_git(f"{sha_a}\trefs/heads/master\n"):
    assert update.resolve_git_remote_ref("https://github.com/a/b.git", "master") == (sha_a, None)
with mock_git(f"{sha_a}\trefs/tags/v1.0\n"):
    assert update.resolve_git_remote_ref("https://github.com/a/b.git", "v1.0") == (sha_a, None)
with mock_git(f"{sha_a}\trefs/tags/v1.0\n{sha_b}\trefs/tags/v1.0^{{}}\n"):
    assert update.resolve_git_remote_ref("https://github.com/a/b.git", "v1.0") == (sha_b, None)
with mock_git(f"{sha_a}\trefs/heads/v1.0\n{sha_c}\trefs/tags/v1.0\n"):
    assert update.resolve_git_remote_ref("https://github.com/a/b.git", "v1.0") is None
with mock_git("", returncode=128):
    assert update.resolve_git_remote_ref("https://github.com/a/b.git", "master") is None

# 11. resolve_flakehub_pinned_url follows 301->307 redirects without downloading body and falls back on error.
class FakeOpener:
    def __init__(self, handler):
        self._handler = handler

    def open(self, req, timeout=30):
        return self._handler(req)

def fh_redirects(req):
    url = req.full_url
    if url == "https://flakehub.com/f/Org/Repo/1":
        raise HTTPError(
            url,
            301,
            "Moved",
            _headers({"Location": "https://api.flakehub.com/f/Org/Repo/1"}),
            None,
        )
    if url == "https://api.flakehub.com/f/Org/Repo/1":
        raise HTTPError(
            url,
            307,
            "Temporary Redirect",
            _headers({"Location": "https://api.flakehub.com/f/pinned/Org/Repo/1.0.0/uuid/source.tar.gz"}),
            None,
        )
    raise AssertionError(f"should stop once /f/pinned/ is reached, got {url}")

def _headers(mapping: dict[str, str]) -> Message:
    msg = Message()
    for k, v in mapping.items():
        msg[k] = v
    return msg

with patch.object(update, "build_opener", return_value=FakeOpener(fh_redirects)):
    assert (
        update.resolve_flakehub_pinned_url("https://flakehub.com/f/Org/Repo/1")
        == "https://api.flakehub.com/f/pinned/Org/Repo/1.0.0/uuid/source.tar.gz"
    )

with patch.object(
    update,
    "build_opener",
    return_value=FakeOpener(lambda req: (_ for _ in ()).throw(URLError("down"))),
):
    assert update.resolve_flakehub_pinned_url("https://flakehub.com/f/Org/Repo/1") is None

# 12. plan_flake_updates handles no-op, single floating input, single parent, out-of-sync, and floating child.
base_lock = {
    "root": "root",
    "nodes": {
        "root": {
            "inputs": {
                "llm-agents": "llm-agents",
                "nix-homebrew": "nix-homebrew",
                "determinate": "determinate",
                "nixpkgs": "nixpkgs",
                "home-manager": "home-manager",
            }
        },
        "llm-agents": {
            "inputs": {"bun2nix": "bun2nix"},
            "locked": {
                "type": "git",
                "url": "https://github.com/numtide/llm-agents.nix.git",
                "rev": sha_a,
                "ref": "refs/heads/main",
                "shallow": True,
                "narHash": "sha256-aaa",
            },
            "original": {"type": "git", "url": "https://github.com/numtide/llm-agents.nix.git", "rev": sha_a, "shallow": True},
        },
        "bun2nix": {
            "locked": {"type": "git", "url": "https://github.com/Mic92/bun2nix.git", "rev": sha_b, "shallow": True, "narHash": "sha256-bbb"},
            "original": {"type": "git", "url": "https://github.com/Mic92/bun2nix.git", "rev": sha_b, "shallow": True},
        },
        "nix-homebrew": {
            "locked": {
                "type": "git",
                "url": "https://github.com/zhaofengli/nix-homebrew.git",
                "rev": sha_a,
                "ref": "refs/heads/main",
                "shallow": True,
                "narHash": "sha256-ccc",
            },
            "original": {"type": "git", "url": "https://github.com/zhaofengli/nix-homebrew.git", "rev": sha_a, "shallow": True},
        },
        "determinate": {
            "locked": {"type": "tarball", "url": "https://api.flakehub.com/f/pinned/DeterminateSystems/determinate/3.25.0/uuid/source.tar.gz", "narHash": "sha256-ddd"},
            "original": {"type": "tarball", "url": "https://api.flakehub.com/f/pinned/DeterminateSystems/determinate/3.25.0/uuid/source.tar.gz"},
        },
        "nixpkgs": {
            "locked": {"type": "git", "url": "https://github.com/NixOS/nixpkgs.git", "rev": sha_a, "ref": "nixpkgs-unstable", "shallow": True, "narHash": "sha256-eee"},
            "original": {"type": "git", "url": "https://github.com/NixOS/nixpkgs.git", "ref": "nixpkgs-unstable", "shallow": True},
        },
        "home-manager": {
            "inputs": {"nixpkgs": ["nixpkgs"]},
            "locked": {"type": "git", "url": "https://github.com/nix-community/home-manager.git", "rev": sha_a, "ref": "master", "shallow": True, "narHash": "sha256-fff"},
            "original": {"type": "git", "url": "https://github.com/nix-community/home-manager.git", "ref": "master", "shallow": True},
        },
    },
}
parent_probes_ok = {
    "llm-agents": (sha_a, "refs/heads/main"),
    "nix-homebrew": (sha_a, "refs/heads/main"),
    "determinate": "https://api.flakehub.com/f/pinned/DeterminateSystems/determinate/3.25.0/uuid/source.tar.gz",
}
remote_probes_ok = {
    "nixpkgs": (sha_a, None),
    "home-manager": (sha_a, None),
}
assert update.plan_flake_updates(base_lock, True, remote_probes_ok, parent_probes_ok) == (False, [], [])
assert update.plan_flake_updates(
    base_lock, True, {**remote_probes_ok, "nixpkgs": (sha_b, None)}, parent_probes_ok
) == (False, [], ["nixpkgs"])
assert update.plan_flake_updates(
    base_lock, True, remote_probes_ok, {**parent_probes_ok, "llm-agents": (sha_b, "refs/heads/main")}
) == (False, ["llm-agents"], ["llm-agents"])
assert update.plan_flake_updates(base_lock, False, remote_probes_ok, parent_probes_ok) == (
    True,
    list(update.PARENT_LOCK_INPUTS),
    [],
)

floating_child_lock = json.loads(json.dumps(base_lock))
floating_child_lock["nodes"]["bun2nix"]["original"].pop("rev")
assert update.plan_flake_updates(floating_child_lock, True, remote_probes_ok, parent_probes_ok) == (
    False,
    ["llm-agents"],
    ["llm-agents"],
)

mismatch_parent_lock = json.loads(json.dumps(base_lock))
mismatch_parent_lock["nodes"]["nix-homebrew"]["locked"]["url"] = "https://github.com/other/repo.git"
assert update.plan_flake_updates(mismatch_parent_lock, True, remote_probes_ok, parent_probes_ok) == (
    False,
    ["nix-homebrew"],
    ["nix-homebrew"],
)

# 13. verify_transport_content skips hashes already verified in existing_lock and catches mismatches.
parents_sample = {
    "llm-agents": {
        "lock": {
            "nodes": {
                "bun2nix": {
                    "locked": {
                        "type": "git",
                        "url": "https://github.com/Mic92/bun2nix.git",
                        "rev": sha_b,
                        "shallow": True,
                        "narHash": "sha256-bbb",
                    }
                }
            }
        }
    }
}
with patch.object(update, "nix_json", side_effect=AssertionError("should skip known narHash")):
    update.verify_transport_content(parents_sample, existing_lock=base_lock)

parents_new = json.loads(json.dumps(parents_sample))
parents_new["llm-agents"]["lock"]["nodes"]["bun2nix"]["locked"]["rev"] = sha_c
with patch.object(update, "nix_json", return_value={"hash": "sha256-bbb"}) as prefetch_ok:
    update.verify_transport_content(parents_new, existing_lock=base_lock)
assert prefetch_ok.call_count == 1

with patch.object(update, "nix_json", return_value={"hash": "sha256-wrong"}):
    try:
        update.verify_transport_content(parents_new, existing_lock=base_lock)
    except RuntimeError as error:
        assert "Git transport changes source content" in str(error)
    else:
        raise AssertionError("expected RuntimeError on narHash mismatch")

# 14. determinate_nixd_up_to_date validates matching daemon/client versions and status message.
nixd_ok_out = (
    "Determinate Nixd daemon version: 3.25.0\n"
    "Determinate Nixd client version: 3.25.0\n\n"
    "You are running the latest version of Determinate Nix.\n"
)
with mock_git(nixd_ok_out):
    assert update.determinate_nixd_up_to_date() == (True, "3.25.0")

nixd_mismatch_out = (
    "Determinate Nixd daemon version: 3.24.0\n"
    "Determinate Nixd client version: 3.25.0\n\n"
    "You are running the latest version of Determinate Nix.\n"
)
with mock_git(nixd_mismatch_out):
    assert update.determinate_nixd_up_to_date() == (False, None)

with mock_git("Determinate Nixd daemon version: 3.24.0\nDeterminate Nixd client version: 3.24.0\n"):
    assert update.determinate_nixd_up_to_date() == (False, None)

with mock_git("", returncode=1):
    assert update.determinate_nixd_up_to_date() == (False, None)

print("PASS: update.py camoufox fallback, grok/ntn caching, fast flake checks, and error propagation checks passed.")
