import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
import cleanup_ledger  # noqa: E402


class CleanupLedgerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.ws = self.root / "keep-1796829489-50a2ce-50a2ce"
        self.ws.mkdir()
        self.ledger = self.root / "keep-1796829489-50a2ce-50a2ce--sess1234--sea-208.jsonl"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_main(self, argv: list[str]) -> tuple[int, str]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = cleanup_ledger.main(argv)
        return rc, buf.getvalue()

    def test_init_add_mark_and_backward_compatibility(self) -> None:
        rc, out = self._run_main(
            [
                "init",
                "--workspace",
                str(self.ws),
                "--session",
                "sess1234",
                "--task",
                "sea-208",
                "--ledger-dir",
                str(self.root / "ledgers"),
            ]
        )
        self.assertEqual(rc, 0)
        ledger_path = Path(out.strip())
        self.assertTrue(ledger_path.is_file())

        rc, add_out = self._run_main(
            [
                "add",
                "--ledger",
                str(ledger_path),
                "--kind",
                "scratch-directory",
                "--id",
                "/tmp/sea-208-scratch",
                "--session",
                "sess1234",
                "--json",
            ]
        )
        self.assertEqual(rc, 0)
        add_rec = json.loads(add_out)
        self.assertEqual(add_rec["type"], "add")

        rc, _ = self._run_main(
            [
                "mark",
                "--ledger",
                str(ledger_path),
                "--status",
                "removed",
                "--entry",
                add_rec["entry"],
                "--id",
                "/tmp/sea-208-scratch",
                "--source",
                str(ledger_path),
            ]
        )
        self.assertEqual(rc, 0)

        # Reject wildcards
        with self.assertRaises(ValueError):
            cleanup_ledger.validate_exact_id("/tmp/sea-208-*")

        # Existing 7-record schema including unreported -> resolved & unresolved -> kept
        unrep_line = json.dumps(
            {
                "time": "2026-12-09T10:00:00Z",
                "type": "unreported",
                "entry": "b41d07c2",
                "agent": "QaRunner",
                "paths": ["/tmp/x"],
            }
        )
        res_line = json.dumps(
            {"time": "2026-12-09T10:05:00Z", "type": "resolved", "entry": "b41d07c2"}
        )
        unres_line = json.dumps(
            {
                "time": "2026-12-09T10:01:00Z",
                "type": "unresolved",
                "entry": "c9e2f415",
                "id": "/tmp/old",
                "evidence": "name match",
            }
        )
        kept_line = json.dumps(
            {
                "time": "2026-12-09T10:06:00Z",
                "type": "kept",
                "entry": "c9e2f415",
                "id": "/tmp/old",
                "reason": "user kept",
            }
        )
        with ledger_path.open("a", encoding="utf-8") as fh:
            for ln in (unrep_line, res_line, unres_line, kept_line):
                fh.write(ln + "\n")

        graph = cleanup_ledger.load_ledger_graph(ledger_path)
        self.assertEqual(graph["adds"], [])
        self.assertEqual(graph["unreported"], [])
        self.assertEqual(graph["unresolved"], [])
        self.assertEqual(graph["malformed_lines"], [])

    def test_graph_child_takeover_and_cycle_validation(self) -> None:
        child = self.root / "keep-1796829489-50a2ce-50a2ce--child111--sub.jsonl"
        takeover = self.root / "keep-1796829489-50a2ce-50a2ce--prev9999--old.jsonl"
        bad_child = self.root / "keep-1796829489-50a2ce-50a2ce--badchild--sub.jsonl"

        self.ledger.write_text(
            "\n".join(
                [
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:00Z",
                            "type": "link",
                            "mode": "child",
                            "ledger": str(child),
                            "session": "child111",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:01:00Z",
                            "type": "link",
                            "mode": "takeover",
                            "ledger": str(takeover),
                            "session": "prev9999",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:02:00Z",
                            "type": "link",
                            "mode": "child",
                            "ledger": str(bad_child),
                            "session": "badchild",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:03:00Z",
                            "type": "add",
                            "entry": "aaaa1111",
                            "kind": "file",
                            "id": "/tmp/a",
                            "session": "sess1234",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:04:00Z",
                            "type": "removed",
                            "entry": "aaaa1111",
                            "id": "/tmp/a",
                            "source": str(self.ledger),
                        }
                    ),
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        child.write_text(
            "\n".join(
                [
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:30Z",
                            "type": "link",
                            "mode": "parent",
                            "ledger": str(self.ledger),
                            "session": "sess1234",
                        }
                    ),
                    # Cyclic link back to root must not infinite-loop
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:40Z",
                            "type": "link",
                            "mode": "child",
                            "ledger": str(self.ledger),
                            "session": "sess1234",
                        }
                    ),
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        takeover.write_text(
            json.dumps(
                {
                    "time": "2026-12-09T10:00:00Z",
                    "type": "add",
                    "entry": "bbbb2222",
                    "kind": "scratch-directory",
                    "id": "/tmp/from-prev",
                    "session": "prev9999",
                }
            )
            + "\n",
            encoding="utf-8",
        )
        # Missing parent backlink
        bad_child.write_text("", encoding="utf-8")

        graph = cleanup_ledger.load_ledger_graph(self.ledger)
        self.assertEqual(len(graph["adds"]), 1)
        self.assertEqual(graph["adds"][0]["entry"], "bbbb2222")
        reasons = {u["reason"] for u in graph["unaccepted_links"]}
        self.assertTrue(any("parent link" in r for r in reasons))
        self.assertTrue(any("cyclic" in r for r in reasons))

    def test_failed_docker_compose_volumes_and_preexisting_isolation(self) -> None:
        self.ledger.write_text(
            json.dumps(
                {
                    "time": "2026-12-09T15:00:00Z",
                    "type": "add",
                    "entry": "1111aaaa",
                    "kind": "scratch-directory",
                    "id": "/tmp/ok",
                    "session": "sess1234",
                }
            )
            + "\n"
            + json.dumps(
                {
                    "time": "2026-12-09T15:01:00Z",
                    "type": "removed",
                    "entry": "1111aaaa",
                    "id": "/tmp/ok",
                    "source": str(self.ledger),
                }
            )
            + "\n",
            encoding="utf-8",
        )

        # Also test compose.yaml custom name discovery
        (self.ws / "compose.yaml").write_text("name: customproj\nservices: {}\n", encoding="utf-8")

        def fake_run_cmd(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[:3] == ["docker", "ps", "-a"] and "-q" in cmd:
                return 0, "", ""
            if cmd[:3] == ["docker", "ps", "-a"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "volume", "ls"]:
                rows = [
                    {"Name": "keep-1796829489-50a2ce-50a2ce_gcs", "Labels": "com.docker.compose.project=keep-1796829489-50a2ce-50a2ce"},
                    {"Name": "keep-1796829489-50a2ce-50a2ce_postgres", "Labels": "com.docker.compose.project=keep-1796829489-50a2ce-50a2ce"},
                    {"Name": "customproj_data", "Labels": "com.docker.compose.project=customproj"},
                    {"Name": "eagleray_postgres", "Labels": "com.docker.compose.project=eagleray"},
                    # Same-prefix preexisting volume created BEFORE session start
                    {"Name": "customproj_legacy", "Labels": "com.docker.compose.project=customproj"},
                ]
                return 0, "\n".join(json.dumps(r) for r in rows), ""
            if cmd[:3] == ["docker", "volume", "inspect"]:
                insp = [
                    {
                        "Name": "keep-1796829489-50a2ce-50a2ce_gcs",
                        "CreatedAt": "2026-12-09T15:02:00Z",
                        "Labels": {"com.docker.compose.project": "keep-1796829489-50a2ce-50a2ce"},
                    },
                    {
                        "Name": "keep-1796829489-50a2ce-50a2ce_postgres",
                        "CreatedAt": "2026-12-09T15:02:01Z",
                        "Labels": {"com.docker.compose.project": "keep-1796829489-50a2ce-50a2ce"},
                    },
                    {
                        "Name": "customproj_data",
                        "CreatedAt": "2026-12-09T15:03:00Z",
                        "Labels": {"com.docker.compose.project": "customproj"},
                    },
                    {
                        "Name": "customproj_legacy",
                        "CreatedAt": "2026-11-01T00:00:00Z",
                        "Labels": {"com.docker.compose.project": "customproj"},
                    },
                ]
                return 0, json.dumps(insp), ""
            if cmd[:3] == ["docker", "network", "ls"]:
                return 0, json.dumps({"Name": "bridge", "Labels": ""}), ""
            if cmd[:3] == ["docker", "compose", "ls"]:
                return (
                    0,
                    json.dumps([{"Name": "keep-1796829489-50a2ce-50a2ce", "Status": "exited(1)", "ConfigFiles": str(self.ws / "compose.yaml")}]),
                    "",
                )
            if cmd[:3] == ["docker", "image", "ls"]:
                # Pulled upstream image must NEVER be flagged
                return 0, json.dumps({"Repository": "postgres", "Tag": "16", "CreatedAt": "2026-12-09 15:02:00 +0000 UTC"}), ""
            if cmd[:2] == ["git", "-C"] and "rev-parse" in cmd:
                return 0, "true\n", ""
            if cmd[:2] == ["git", "-C"] and "worktree" in cmd:
                return 0, f"worktree {self.ws}\nbranch refs/heads/main\n", ""
            if cmd[:2] == ["git", "-C"] and "for-each-ref" in cmd:
                return 0, "", ""
            if cmd[:2] == ["git", "-C"] and "stash" in cmd:
                return 0, "", ""
            if cmd[:2] == ["git", "-C"] and "status" in cmd:
                payload = "!! .env\0!! node_modules/\0!! apps/app/dist/\0!! apps/docs/.output/\0"
                return 0, payload, ""
            if cmd[:1] == ["ps"]:
                return 0, "  100   1 /bin/zsh\n", ""
            return 0, "", ""

        with (
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run_cmd),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "ok", "shared_tab_count": 1}, []),
            ),
            mock.patch.object(cleanup_ledger, "DEFAULT_LEDGER_DIR", str(self.root / "ledgers")),
        ):
            # Materialize ignored files in ws to test advisory probe
            (self.ws / ".env").write_text("SECRET=1", encoding="utf-8")
            (self.ws / "node_modules").mkdir()
            (self.ws / "apps" / "app" / "dist").mkdir(parents=True)
            (self.ws / "apps" / "docs" / ".output").mkdir(parents=True)

            rc, out = self._run_main(
                ["sweep", "--ledger", str(self.ledger), "--workspace", str(self.ws), "--json"]
            )

        self.assertEqual(rc, 1)
        data = json.loads(out)
        cand_by_id = {c["id"]: c for c in data["candidates"]}
        self.assertIn("keep-1796829489-50a2ce-50a2ce", cand_by_id)
        self.assertEqual(cand_by_id["keep-1796829489-50a2ce-50a2ce"]["kind"], "compose-stack")
        self.assertIn("keep-1796829489-50a2ce-50a2ce_gcs", cand_by_id)
        self.assertIn("keep-1796829489-50a2ce-50a2ce_postgres", cand_by_id)
        self.assertIn("customproj_data", cand_by_id)
        self.assertNotIn("eagleray_postgres", cand_by_id)
        self.assertEqual(cand_by_id["keep-1796829489-50a2ce-50a2ce_gcs"]["ownership"], "unproven")
        self.assertFalse(cand_by_id["keep-1796829489-50a2ce-50a2ce_gcs"]["preexisting_likely"])
        self.assertTrue(cand_by_id["customproj_legacy"]["preexisting_likely"])

        adv_ids = {a["id"] for a in data["advisory"]}
        self.assertEqual(adv_ids, {"apps/app/dist", "apps/docs/.output"})

    def test_advisory_only_exits_zero_and_unavailable_exits_two(self) -> None:
        self.ledger.write_text("", encoding="utf-8")
        (self.ws / "apps" / "app" / "dist").mkdir(parents=True)

        def fake_run_ok(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[0] == "docker":
                if "ps" in cmd and "-q" in cmd:
                    return 0, "", ""
                return 0, "", ""
            if cmd[:2] == ["git", "-C"] and "rev-parse" in cmd:
                return 0, "true\n", ""
            if cmd[:2] == ["git", "-C"] and "worktree" in cmd:
                return 0, f"worktree {self.ws}\n", ""
            if cmd[:2] == ["git", "-C"] and "status" in cmd:
                return 0, "!! apps/app/dist/\0!! .env.local\0", ""
            if cmd[0] == "ps":
                return 0, "", ""
            return 0, "", ""

        with (
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run_ok),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "unavailable", "reason": "conn refused"}, []),
            ),
        ):
            rc_fail, _ = self._run_main(
                ["sweep", "--ledger", str(self.ledger), "--workspace", str(self.ws), "--json"]
            )
            self.assertEqual(rc_fail, 2)

            rc_ok, out_ok = self._run_main(
                [
                    "sweep",
                    "--ledger",
                    str(self.ledger),
                    "--workspace",
                    str(self.ws),
                    "--allow-unavailable",
                    "camofox",
                    "--json",
                ]
            )
            self.assertEqual(rc_ok, 0)
            data = json.loads(out_ok)
            self.assertTrue(data["clean"])
            self.assertEqual(len(data["advisory"]), 1)

    def test_tmpdir_token_filtering_and_malformed_jsonl(self) -> None:
        self.ledger.write_text("{not valid json\n", encoding="utf-8")
        tmpdir = self.root / "macos_tmpdir"
        tmpdir.mkdir()
        (tmpdir / "unrelated-uuid-12345").mkdir()
        (tmpdir / "sea-208-proof").mkdir()

        def fake_run_ok(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[0] == "docker":
                return 0, "", ""
            if cmd[0] == "ps":
                return 0, "", ""
            return 0, "", ""

        with (
            mock.patch.dict(os.environ, {"TMPDIR": str(tmpdir)}),
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run_ok),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "ok", "shared_tab_count": 0}, []),
            ),
        ):
            rc, out = self._run_main(["sweep", "--ledger", str(self.ledger), "--json"])
        self.assertEqual(rc, 1)
        data = json.loads(out)
        self.assertEqual(len(data["malformed_lines"]), 1)
        fs_ids = {Path(c["id"]).name for c in data["candidates"] if c["kind"] == "scratch-path"}
        self.assertEqual(fs_ids, {"sea-208-proof"})

    def test_unresolved_and_kept_suppresses_repeated_candidate(self) -> None:
        self.ledger.write_text("", encoding="utf-8")
        other_wt = str(self.root / "wt-other-session")

        def fake_run_wt(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[0] == "docker":
                return 0, "", ""
            if cmd[:2] == ["git", "-C"] and "rev-parse" in cmd:
                return 0, "true\n", ""
            if cmd[:2] == ["git", "-C"] and "worktree" in cmd:
                return (
                    0,
                    f"worktree {self.ws}\nbranch refs/heads/main\n\nworktree {other_wt}\nbranch refs/heads/other\n",
                    "",
                )
            if cmd[:2] == ["git", "-C"] and "status" in cmd:
                return 0, "", ""
            if cmd[0] == "ps":
                return 0, "", ""
            return 0, "", ""

        Path(other_wt).mkdir()
        rc, out = self._run_main(
            [
                "mark",
                "--ledger",
                str(self.ledger),
                "--status",
                "unresolved",
                "--id",
                other_wt,
                "--evidence",
                "created during session window on shared repo",
                "--json",
            ]
        )
        self.assertEqual(rc, 0)
        unres = json.loads(out)

        with (
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run_wt),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "ok", "shared_tab_count": 0}, []),
            ),
        ):
            # While unresolved stays open, exit is 1 via open_unresolved without duplicating in candidates
            rc1, out1 = self._run_main(
                ["sweep", "--ledger", str(self.ledger), "--workspace", str(self.ws), "--json"]
            )
            self.assertEqual(rc1, 1)
            d1 = json.loads(out1)
            self.assertEqual(len(d1["open_unresolved"]), 1)
            self.assertEqual(d1["candidates"], [])

            # Once marked kept, sweep exits 0 cleanly and stays suppressed
            rc_k, _ = self._run_main(
                [
                    "mark",
                    "--ledger",
                    str(self.ledger),
                    "--status",
                    "kept",
                    "--entry",
                    unres["entry"],
                    "--id",
                    other_wt,
                    "--reason",
                    "belongs to concurrent session",
                ]
            )
            self.assertEqual(rc_k, 0)

            rc2, out2 = self._run_main(
                ["sweep", "--ledger", str(self.ledger), "--workspace", str(self.ws), "--json"]
            )
            self.assertEqual(rc2, 0)
            self.assertTrue(json.loads(out2)["clean"])

    def test_kst_timestamp_indented_compose_name_and_project_isolation(self) -> None:
        # Session started at 05:30Z (14:30 KST)
        ledger = self.root / "postgres--sess9999--postgres.jsonl"
        ledger.write_text(
            json.dumps(
                {
                    "time": "2026-12-09T05:30:00Z",
                    "type": "add",
                    "entry": "11223344",
                    "kind": "scratch-file",
                    "id": "/tmp/a",
                    "session": "sess9999",
                }
            )
            + "\n"
            + json.dumps(
                {
                    "time": "2026-12-09T05:31:00Z",
                    "type": "removed",
                    "entry": "11223344",
                    "id": "/tmp/a",
                    "source": str(ledger),
                }
            )
            + "\n",
            encoding="utf-8",
        )
        ws = self.root / "postgres"
        ws.mkdir()
        # Indented volume name must NOT be parsed as top-level Compose project name
        (ws / "compose.yaml").write_text(
            "services:\n  db:\n    image: postgres:17\nvolumes:\n  pg:\n    external: true\n    name: eagleray_postgres\n",
            encoding="utf-8",
        )

        def fake_run(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[:3] == ["docker", "ps", "-a"] and "-q" in cmd:
                return 0, "", ""
            if cmd[:3] == ["docker", "ps", "-a"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "volume", "ls"]:
                rows = [
                    # Explicitly belongs to another Compose project -> must NOT be flagged even when task/ws is postgres
                    {"Name": "eagleray_postgres", "Labels": "com.docker.compose.project=eagleray"},
                    # Unrelated volume matching no prefix -> safe
                    {"Name": "other_postgres_vol", "Labels": "com.docker.compose.project=other"},
                ]
                return 0, "\n".join(json.dumps(r) for r in rows), ""
            if cmd[:3] == ["docker", "network", "ls"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "compose", "ls"]:
                return (
                    0,
                    json.dumps([{"Name": "keep-1796829489-50a2ce-50a2ce", "Status": "exited(1)", "ConfigFiles": str(self.ws / "compose.yaml")}]),
                    "",
                )
            if cmd[:3] == ["docker", "image", "ls"]:
                rows = [
                    # Pulled third-party image with registry slash -> must NEVER be flagged even when task=postgres
                    {
                        "Repository": "ghcr.io/org/postgres",
                        "Tag": "17",
                        "CreatedAt": "2026-12-09 14:20:00 +0900 KST",
                    },
                    # Pulled official image matching repo==task -> only local-project prefix matches, Wait: repo=="postgres" has workspace basename "postgres"!
                    # Use a non-collision workspace for pulled official image check via ghcr.io + KST preexisting check
                    {
                        "Repository": "postgres-local",
                        "Tag": "dev",
                        # 14:21:05 +0900 KST == 05:21:05Z (< 05:30:00Z session start => preexisting_likely=True)
                        "CreatedAt": "2026-12-09 14:21:05 +0900 KST",
                    },
                ]
                return 0, "\n".join(json.dumps(r) for r in rows), ""
            if cmd[0] == "ps":
                return 0, "", ""
            return 0, "", ""

        with (
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "ok", "shared_tab_count": 0}, []),
            ),
        ):
            rc, out = self._run_main(["sweep", "--ledger", str(ledger), "--workspace", str(ws), "--json"])

        self.assertEqual(rc, 1)
        data = json.loads(out)
        cand_by_id = {c["id"]: c for c in data["candidates"]}
        self.assertNotIn("eagleray_postgres", cand_by_id)
        self.assertNotIn("ghcr.io/org/postgres:17", cand_by_id)
        self.assertIn("postgres-local:dev", cand_by_id)
        self.assertTrue(cand_by_id["postgres-local:dev"]["preexisting_likely"])

    def test_empty_takeover_invalid_types_and_probe_edge_cases(self) -> None:
        empty_takeover = self.root / "searchd--prev0001--old.jsonl"
        empty_takeover.write_text("", encoding="utf-8")

        ws = self.root / "searchd"
        ws.mkdir()
        ledger = self.root / "searchd--sess1234abcd--docs.jsonl"

        # Symlink target to simulate macOS /tmp -> /private/tmp normalization in git worktrees & broken symlinks
        alias_dir = self.root / "alias-wt"
        real_wt = self.root / "real-wt"
        real_wt.mkdir()
        alias_dir.symlink_to(real_wt)

        broken_link = self.root / "tmp_root" / "searchd-broken-link"
        broken_link.parent.mkdir()
        broken_link.symlink_to(self.root / "nonexistent-target")

        ledger.write_text(
            "\n".join(
                [
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:00Z",
                            "type": "link",
                            "mode": "takeover",
                            "ledger": str(empty_takeover),
                            "session": "prev0001",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:01Z",
                            "type": "add",
                            "entry": "wt000001",
                            "kind": "git-worktree",
                            "id": str(alias_dir),
                            "session": "sess1234abcd",
                        }
                    ),
                    json.dumps(
                        {
                            "time": "2026-12-09T12:00:02Z",
                            "type": "add",
                            "entry": "br000001",
                            "kind": "scratch-path",
                            "id": str(broken_link),
                            "session": "sess1234abcd",
                        }
                    ),
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        # Fake ~/.cache/searchd should NOT be flagged by bare workspace name in ~/.cache
        fake_home = self.root / "home"
        (fake_home / ".cache" / "searchd").mkdir(parents=True)

        def fake_run(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[:3] == ["docker", "ps", "-a"] and "-q" in cmd:
                return 0, "", ""
            if cmd[:3] == ["docker", "ps", "-a"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "volume", "ls"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "network", "ls"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "compose", "ls"]:
                return (
                    0,
                    json.dumps([{"Name": "keep-1796829489-50a2ce-50a2ce", "Status": "exited(1)", "ConfigFiles": str(self.ws / "compose.yaml")}]),
                    "",
                )
            if cmd[:3] == ["docker", "image", "ls"]:
                return 0, "", ""
            if cmd[:2] == ["git", "-C"] and "rev-parse" in cmd:
                return 0, "true\n", ""
            if cmd[:2] == ["git", "-C"] and "worktree" in cmd:
                return (
                    0,
                    f"worktree {ws}\nbranch refs/heads/main\n\nworktree {real_wt.resolve()}\nbranch refs/heads/tmp\n",
                    "",
                )
            if cmd[:2] == ["git", "-C"] and "status" in cmd:
                return 0, "", ""
            if cmd[0] == "ps":
                # Neither generic 'docs'/'searchd' nor 'omo' should be flagged; only matching session/ws path
                return (
                    0,
                    "  200   1 /usr/local/bin/omo --task docs\n"
                    "  201   1 /usr/local/bin/gopls -logfile /data/tmp/searchd.log\n"
                    "  202   1 node /tmp/docs-preview --session sess1234abcd\n",
                    "",
                )
            return 0, "", ""

        camo_payload = json.dumps(
            {"tabs": [{"tabId": "tab-99", "sessionKey": "sess1234abcd", "url": "http://example.com"}]}
        ).encode("utf-8")

        class _FakeResp:
            def __enter__(self) -> "_FakeResp":
                return self

            def __exit__(self, *args: object) -> None:
                return None

            def read(self) -> bytes:
                return camo_payload

        with (
            mock.patch.dict(os.environ, {"HOME": str(fake_home), "TMPDIR": str(broken_link.parent)}),
            mock.patch.object(cleanup_ledger, "SYSTEM_TMP_ROOTS", ()),
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_run),
            mock.patch("urllib.request.urlopen", return_value=_FakeResp()),
        ):
            rc, out = self._run_main(["sweep", "--ledger", str(ledger), "--workspace", str(ws), "--json"])

        self.assertEqual(rc, 1)
        data = json.loads(out)
        # Empty takeover ledger accepted cleanly!
        self.assertEqual(data["unaccepted_links"], [])
        # Normalized worktree & broken symlink already tracked in open_adds, so NOT duplicated in candidates
        cands = data["candidates"]
        self.assertEqual([c["id"] for c in cands if c["kind"] == "git-worktree"], [])
        self.assertEqual([c["id"] for c in cands if c["kind"] == "scratch-path"], [])
        # Only pid 202 matching session id flagged (not omo / gopls)
        self.assertEqual([c["id"] for c in cands if c["kind"] == "process"], ["202"])
        # Camofox tab auto-matched via session_id without needing --camofox-session-key
        self.assertEqual([c["id"] for c in cands if c["kind"] == "camofox-tab"], ["tab-99"])

    def test_docker_image_error_fails_closed_and_unknown_type_rejected(self) -> None:
        self.ledger.write_text(
            json.dumps({"time": "2026-12-09T12:00:00Z", "type": "remove", "entry": "x"}) + "\n",
            encoding="utf-8",
        )

        def fake_img_err(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
            if cmd[:3] == ["docker", "ps", "-a"]:
                return 0, "", ""
            if cmd[:3] == ["docker", "image", "ls"]:
                return 1, "", "image daemon error"
            return 0, "", ""

        with (
            mock.patch.object(cleanup_ledger, "run_cmd", side_effect=fake_img_err),
            mock.patch.object(
                cleanup_ledger,
                "probe_camofox",
                return_value=({"status": "ok", "shared_tab_count": 0}, []),
            ),
        ):
            rc, out = self._run_main(["sweep", "--ledger", str(self.ledger), "--json"])

        self.assertEqual(rc, 2)
        data = json.loads(out)
        self.assertEqual(data["probes"]["docker"]["status"], "error")
        self.assertEqual(len(data["malformed_lines"]), 1)


if __name__ == "__main__":
    unittest.main()
