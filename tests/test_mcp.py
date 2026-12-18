"""Integration checks with the real executable. Python 3, no dependencies."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
import unittest

APP = Path(sys.argv.pop(1)).absolute()


def request(method, rid=None, **params):
    message = dict(jsonrpc="2.0", method=method, params=params)
    if rid is not None:
        message["id"] = rid
    return json.dumps(message)


def call(rid, **args):
    return request("tools/call", rid, name="disk_usage", arguments=args)


def duplicates(rid, **args):
    return request("tools/call", rid, name="disk_duplicates", arguments=args)


def run(*messages):
    process = subprocess.run([APP], input="\n".join(messages) + "\n",
                             capture_output=True, text=True, timeout=45, check=True)
    replies = {}
    for line in process.stdout.splitlines():
        obj = json.loads(line)
        assert obj["jsonrpc"] == "2.0" and obj["id"] not in replies, obj
        replies[obj["id"]] = obj
    return replies


def result(message):
    obj = message["result"]
    assert obj["isError"] is False, obj
    data = obj["structuredContent"]
    assert json.loads(obj["content"][0]["text"]) == data
    return data


class DiskUsageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.path = str(self.root)

    def test_discovery(self):
        replies = run(request("initialize", 0, protocolVersion="2025-11-25",
                              capabilities={}, clientInfo={"name": "tests", "version": "1"}),
                      request("notifications/initialized"), request("tools/list", 1),
                      request("tools/call", 2, name="disk_overview"),
                      request("ping", "ping"))
        self.assertEqual(set(replies), {0, 1, 2, "ping"})
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-11-25")
        tools = replies[1]["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["disk_overview", "disk_usage", "disk_duplicates",
                                             "disk_worktrees", "disk_growth"])
        self.assertTrue(all(t["annotations"]["readOnlyHint"] for t in tools))
        overview = result(replies[2])
        self.assertTrue(any(v["capacity_bytes"] > 0 and isinstance(v["read_only"], bool)
                            for v in overview["volumes"]))
        self.assertTrue(all(Path(path).is_dir() for path in overview["suggested_paths"]))

    def test_modern_client(self):
        key = "io.modelcontextprotocol/protocolVersion"
        meta = {key: "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}}
        replies = run(request("server/discover", 1, _meta=meta), request("tools/list", 2, _meta=meta),
                      request("tools/call", 3, _meta=meta, name="disk_usage", arguments={"path": self.path}),
                      request("server/discover", 4, _meta={key: "2099-01-01"}))
        for rid in (1, 2, 3):
            self.assertEqual(replies[rid]["result"]["resultType"], "complete")
        self.assertIn(meta[key], replies[1]["result"]["supportedVersions"])
        self.assertEqual(result(replies[3])["allocated_bytes"], 0)
        self.assertEqual(replies[4]["error"]["code"], -32022)

    def test_invalid_requests_preserve_session(self):
        replies = run("bad JSON", request("bogus", 1), request("tools/call", 2, name="delete"),
                      call(3), call(4, path="relative"), call(5, path=self.path + "/missing"),
                      call(6, path=self.path, limit=True), call(7, path=self.path, limit=51),
                      call(8, path=self.path, rank_by="mtime"), call(9, path=self.path, timeout_seconds=1.5),
                      call(10, path=self.path + "\x00ignored"), call(11, path=self.path, other=True),
                      call(12, path=self.path, limit=0), call(13, path=self.path))
        self.assertEqual([replies[k]["error"]["code"] for k in (None, 1, 2)], [-32700, -32601, -32602])
        for rid in range(3, 13):
            self.assertIs(replies[rid]["result"]["isError"], True)
        self.assertIs(result(replies[13])["partial"], False)

    def test_growth_compares_all_children_and_rolls_forward(self):
        big = self.root / "unchanged"
        big.write_bytes(b"a" * 32768)
        folder = self.root / "small 🐳"
        folder.mkdir()
        (folder / "old").write_bytes(b"b" * 4096)
        removed = self.root / "gone"
        removed.write_bytes(b"x" * 8192)
        with subprocess.Popen([APP], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as server:
            def growth(**args):
                server.stdin.write(request("tools/call", 1, name="disk_growth",
                                           arguments=dict(path=self.path, **args)) + "\n")
                server.stdin.flush()
                return result(json.loads(server.stdout.readline()))

            start = growth(limit=1)
            self.assertIs(start["partial"], False)
            self.assertNotIn("delta_bytes", start)
            added = self.root / "new"
            added.write_bytes(b"y" * 4096)
            removed.unlink()
            (folder / "new").write_bytes(b"c" * 16384)
            second = growth(baseline_id=start["snapshot_id"], limit=1)
            self.assertEqual(second["increases"][0]["path"], str(folder))
            self.assertEqual(second["increases"][0]["delta_bytes"], 16384)
            self.assertEqual(second["decreases"][0]["delta_bytes"], -8192)
            self.assertEqual(second["decreases"][0]["change"], "removed")
            self.assertEqual(second["delta_bytes"], 12288)
            again = growth(baseline_id=start["snapshot_id"])
            self.assertEqual(again["increases"][1]["change"], "added")
            self.assertEqual(growth(baseline_id=second["snapshot_id"])["delta_bytes"], 0)
            server.stdin.close()

    def test_growth_rejects_replaced_root_and_incomplete_walk(self):
        child = self.root / "dir"
        child.mkdir()
        with subprocess.Popen([APP], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as server:
            def scan(path, **args):
                server.stdin.write(request("tools/call", 1, name="disk_growth",
                                           arguments=dict(path=str(path), **args)) + "\n")
                server.stdin.flush()
                return json.loads(server.stdout.readline())

            baseline = result(scan(child))["snapshot_id"]
            self.assertTrue(scan(self.root, baseline_id=baseline)["result"]["isError"])
            child.rename(self.root / "old")
            child.mkdir()
            self.assertTrue(scan(child, baseline_id=baseline)["result"]["isError"])
            if os.getuid():
                child.chmod(0)
                try:
                    partial = result(scan(self.root))
                    self.assertTrue(partial["partial"])
                    self.assertNotIn("snapshot_id", partial)
                finally:
                    child.chmod(0o700)
            retained = result(scan(self.root))["snapshot_id"]
            for _ in range(7):
                result(scan(self.root))
            self.assertEqual(result(scan(self.root, baseline_id=retained))["delta_bytes"], 0)
            self.assertTrue(scan(self.root, baseline_id=retained)["result"]["isError"])
            server.stdin.close()

    def test_growth_overflow_does_not_make_a_baseline(self):
        for i in range(8193):
            (self.root / str(i)).touch()
        d = result(run(request("tools/call", 1, name="disk_growth", arguments={"path": self.path}))[1])
        self.assertIs(d["partial"], True)
        self.assertIs(d["snapshot_limit_exceeded"], True)
        self.assertNotIn("snapshot_id", d)

    def test_audit_invalid_arguments(self):
        calls = [("disk_growth", {"baseline_id": "expired"}),
                 ("disk_growth", {"baseline_id": 1}),
                 ("disk_growth", {"rank_by": "logical"}),
                 ("disk_growth", {"limit": False}),
                 ("disk_worktrees", {"base": "--all"}),
                 ("disk_worktrees", {"inactive_days": -1}),
                 ("disk_worktrees", {"inactive_days": True}),
                 ("disk_worktrees", {"offset": -1}),
                 ("disk_worktrees", {"timeout_seconds": 0}),
                 ("disk_worktrees", {})]
        replies = run(*(request("tools/call", i, name=name, arguments=dict(path=self.path, **args))
                        for i, (name, args) in enumerate(calls)), call(100, path=self.path))
        for i in range(len(calls)):
            self.assertTrue(replies[i]["result"]["isError"])
        self.assertFalse(result(replies[100])["partial"])

    def make_repository(self):
        main = self.root / "main"
        main.mkdir()

        def git(path, *args):
            subprocess.run(["/usr/bin/git", "-C", path, "-c", "user.name=Fixture",
                            "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgSign=false",
                            "-c", "core.hooksPath=/dev/null", *args], check=True, capture_output=True,
                           env={**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"})

        git(main, "init", "-b", "main")
        (main / "tracked").write_bytes(os.urandom(16384))
        (main / ".gitignore").write_text("ignored\n")
        git(main, "add", ".")
        git(main, "commit", "-m", "root")
        return main, git

    def test_worktrees_status_size_and_ancestry(self):
        main, git = self.make_repository()
        clean = self.root / "space 🐳"
        dirty = self.root / "dirty"
        ignored = self.root / "ignored"
        ahead = self.root / "ahead"
        locked = self.root / "locked"
        for p in (clean, dirty, ignored, ahead, locked):
            git(main, "worktree", "add", "--detach", p)
        (dirty / "unknown").write_bytes(b"x" * 65536)
        (ignored / "ignored").write_text("keep")
        git(ahead, "commit", "--allow-empty", "-m", "unmerged")
        git(main, "worktree", "lock", locked)
        index = (main / ".git" / "worktrees" / dirty.name / "index")
        stamp = index.stat().st_mtime_ns
        args = dict(path=str(main), base="main", inactive_days=0)
        replies = run(*(request("tools/call", i, name="disk_worktrees", arguments={**args, **changes})
                        for i, changes in enumerate([{}, {"limit": 1}, {"base": "missing"},
                                                    {"inactive_days": 3}, {"path": str(clean)},
                                                    {"offset": 1}])))
        d = result(replies[0])
        trees = {t["path"]: t for t in d["worktrees"]}
        self.assertEqual(d["linked_count"], 5)
        self.assertNotIn(str(main), trees)
        self.assertIs(d["partial"], False)
        self.assertIs(trees[str(clean)]["review_candidate"], True)
        self.assertIs(trees[str(clean)]["clean"], True)
        self.assertIs(trees[str(clean)]["merged"], True)
        self.assertIs(trees[str(dirty)]["clean"], False)
        self.assertFalse(trees[str(ignored)]["clean"])
        self.assertFalse(trees[str(ahead)]["merged"])
        self.assertTrue(trees[str(locked)]["locked"])
        self.assertEqual(sum(t["review_candidate"] for t in trees.values()), 1)
        self.assertGreaterEqual(trees[str(dirty)]["allocated_bytes"], 81920)
        self.assertGreaterEqual(trees[str(dirty)]["private_bytes"], 65536)
        self.assertEqual(result(replies[1])["worktrees"][0]["path"], str(dirty))
        self.assertEqual(result(replies[1])["next_offset"], 1)
        self.assertEqual(result(replies[5])["worktrees"], d["worktrees"][1:])
        self.assertIsNone(result(replies[5])["next_offset"])
        for i in (2, 3, 4):
            self.assertFalse(any(t["review_candidate"] for t in result(replies[i])["worktrees"]))
        self.assertEqual(index.stat().st_mtime_ns, stamp)

    def test_worktree_pending_operation_and_removed_submodule(self):
        main, git = self.make_repository()
        tree = self.root / "linked"
        head = subprocess.check_output(["/usr/bin/git", "-C", main, "rev-parse", "HEAD"], text=True).strip()
        git(main, "update-index", "--add", "--cacheinfo", "160000," + head + ",child")
        git(main, "commit", "-m", "add gitlink")
        git(main, "worktree", "add", "--detach", tree)
        git(tree, "update-index", "--force-remove", "child")

        def audit():
            return result(run(request("tools/call", 1, name="disk_worktrees",
                                      arguments=dict(path=str(main), base="main", inactive_days=0)))[1])

        self.assertIs(audit()["worktrees"][0]["clean"], False)
        git(tree, "reset", "--hard", head)
        git(tree, "merge", "--no-ff", "--no-commit", "main")
        self.assertTrue((main / ".git/worktrees/linked/MERGE_HEAD").exists())
        row = audit()["worktrees"][0]
        self.assertIsNone(row["clean"])
        self.assertIs(row["review_candidate"], False)

    def test_worktree_split_index_is_not_refreshed(self):
        main, git = self.make_repository()
        tree = self.root / "split"
        git(main, "worktree", "add", "--detach", tree)
        git(tree, "update-index", "--split-index")
        admin = main / ".git" / "worktrees" / "split"
        timestamps = {p: p.stat().st_mtime_ns for p in admin.glob("sharedindex.*")}
        self.assertTrue(timestamps)
        d = result(run(request("tools/call", 1, name="disk_worktrees",
                               arguments=dict(path=str(main), base="main", inactive_days=0)))[1])
        self.assertIs(d["partial"], True)
        self.assertIsNone(d["worktrees"][0]["clean"])
        self.assertIs(d["worktrees"][0]["review_candidate"], False)
        for file, timestamp in timestamps.items():
            self.assertEqual(file.stat().st_mtime_ns, timestamp)

    def test_worktree_hidden_changes_and_filters(self):
        main, git = self.make_repository()
        for flag in ("assume-unchanged", "skip-worktree"):
            p = self.root / flag
            git(main, "worktree", "add", "--detach", p)
            git(p, "update-index", "--" + flag, "tracked")
            (p / "tracked").write_text("locally edited")

        def audit():
            return result(run(request("tools/call", 1, name="disk_worktrees",
                                      arguments=dict(path=str(main), base="main", inactive_days=0)))[1])

        rows = audit()["worktrees"]
        self.assertEqual(len(rows), 2)
        for t in rows:
            self.assertIsNot(t["clean"], True)
            self.assertFalse(t["review_candidate"])
        marker = self.root / "unexpected"
        git(main, "config", "filter.test.clean", f"touch '{marker}' && cat")
        git(main, "config", "core.fsmonitor", f"touch '{marker}'")
        p = self.root / "filter"
        git(main, "worktree", "add", "--detach", p)
        (p / ".gitattributes").write_text("tracked filter=test\n")
        (p / "tracked").write_text("changed")
        marker.unlink(missing_ok=True)
        self.assertFalse(any(t["review_candidate"] for t in audit()["worktrees"]))
        self.assertFalse(marker.exists())

    def test_known_sizes_and_drilldown(self):
        hidden = self.root / ".hidden" / "test.app" / "Contents"
        hidden.mkdir(parents=True)
        large = hidden / 'large "quoted" 🐳\n.data'
        large.write_bytes(os.urandom(96 * 1024))
        (self.root / "empty").mkdir()
        other = self.root / "small"
        other.write_bytes(b"123")
        sparse = self.root / "sparse"
        with sparse.open("wb") as file:
            file.truncate(8 * 1024 * 1024)
        (hidden / "loop").symlink_to(self.root)
        (self.root / "link").symlink_to(large)
        (self.root / "duplicate").hardlink_to(other)
        files = [other, large, sparse]
        expected = sum(f.stat().st_blocks * 512 for f in files)
        logical = sum(f.stat().st_size for f in files)
        replies = run(call(1, path=self.path + "///", limit=1),
                      call(2, path=self.path, rank_by="logical", limit=2),
                      call(3, path=str(hidden / "loop") + "/"),
                      call(4, path=str(large)))
        data = result(replies[1])
        self.assertIs(data["partial"], False)
        self.assertEqual((data["files"], data["directories"]), (4, 4))
        self.assertEqual((data["duplicate_hardlinks"], data["skipped_symlinks"]), (1, 2))
        self.assertEqual((data["allocated_bytes"], data["logical_bytes"]), (expected, logical))
        self.assertEqual(data["path"], self.path)
        self.assertEqual(data["children"][0]["path"], str(self.root / ".hidden"))
        self.assertEqual(data["nested_directories"][0]["path"], str(hidden.parent))
        self.assertEqual([f["path"] for f in data["largest_files"]], [str(large)])
        drill = result(run(call(1, path=data["children"][0]["path"]))[1])
        self.assertEqual(drill["allocated_bytes"], large.stat().st_blocks * 512)
        self.assertEqual([f["path"] for f in result(replies[2])["largest_files"]], [str(sparse), str(large)])
        for k in (3, 4):
            self.assertIs(replies[k]["result"]["isError"], True)

    def test_partial_and_exclusions(self):
        (self.root / ".resolve").mkdir()
        (self.root / ".resolve" / "excluded").write_bytes(b"excluded")
        locked = self.root / "unreadable"
        locked.mkdir()
        (locked / "invisible").write_bytes(b"hidden")
        locked.chmod(0)
        self.addCleanup(locked.chmod, stat.S_IRWXU)
        if os.access(locked, os.R_OK):
            self.skipTest("Test requires normal user permissions")
        data = result(run(call(1, path=self.path))[1])
        self.assertIs(data["partial"], True)
        self.assertFalse(data["timed_out"])
        self.assertEqual(data["errors"], 1)
        self.assertEqual(data["error_examples"][0]["path"], str(locked))
        self.assertEqual((data["excluded_entries"], data["logical_bytes"]), (1, 0))

    def test_duplicates_need_equal_contents_and_private_bytes(self):
        data = os.urandom(2**20)
        (self.root / "a").write_bytes(data)
        (self.root / "nested").mkdir()
        (self.root / "nested" / ".b").write_bytes(data)
        (self.root / "different").write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        (self.root / "link").symlink_to("a")
        (self.root / "also").write_bytes(data)
        (self.root / "hardlink").hardlink_to(self.root / "also")
        (self.root / "empty").touch()
        (self.root / "small").write_bytes(b"abc")
        r = result(run(duplicates(1, path=self.path))[1])
        self.assertFalse(r["partial"])
        self.assertEqual(r["duplicate_groups"], 1)
        self.assertEqual(r["skipped_hardlink_files"], 2)
        self.assertEqual(r["skipped_symlinks"], 1)
        group = r["groups"][0]
        self.assertEqual(group["copies"], 2)
        self.assertEqual({item["path"] for item in group["examples"]}, {self.path + "/a", self.path + "/nested/.b"})
        self.assertEqual(group["file_bytes"], len(data))
        self.assertEqual(r["duplicate_bytes"], len(data))
        self.assertEqual(r["potential_savings_bytes"], len(data))
        self.assertEqual((self.root / "a").read_bytes(), data)

    def test_existing_clones_and_independent_copy(self):
        a = self.root / "a"
        data = os.urandom(2**20)
        a.write_bytes(data)
        subprocess.run(["/bin/cp", "-c", a, self.root / "b"], check=True)
        args = dict(path=self.path)
        r = result(run(duplicates(1, **args))[1])
        self.assertEqual(r["potential_savings_bytes"], 0)
        self.assertEqual(r["already_shared_files"], 2)
        (self.root / "c").write_bytes(data)
        r = result(run(duplicates(1, **args))[1])
        self.assertEqual(r["potential_savings_bytes"], len(data))
        self.assertEqual(r["groups"][0]["copies"], 3)
        self.assertEqual(r["duplicate_bytes"], len(data) * 2)
        samples = r["groups"][0]["examples"]
        self.assertEqual(samples[0]["private_bytes"], 0)
        self.assertEqual(samples[1], {"path": self.path + "/c", "private_bytes": len(data)})

    def test_duplicate_limit_and_size_ranges(self):
        for size in (65536, 131072):
            data = os.urandom(size)
            for i in range(7):
                (self.root / f"{size}-{i}").write_bytes(data)
        replies = run(duplicates(1, path=self.path, min_bytes=65536, limit=1),
                      duplicates(2, path=self.path, min_bytes=65536, max_bytes=131071),
                      duplicates(3, path=self.path))
        r = result(replies[1])
        self.assertEqual(r["duplicate_groups"], 2)
        self.assertEqual(r["potential_savings_bytes"], 6 * (65536 + 131072))
        self.assertEqual(len(r["groups"]), 1)
        self.assertEqual(r["groups"][0]["file_bytes"], 131072)
        self.assertLess(len(r["groups"][0]["examples"]), 7)
        self.assertEqual(result(replies[2])["potential_savings_bytes"], 6 * 65536)
        self.assertEqual(result(replies[3])["duplicate_groups"], 0)

    def test_duplicate_errors(self):
        bad = [dict(min_bytes=-1), dict(min_bytes=True), dict(min_bytes=0), dict(min_bytes=2.5),
               dict(min_bytes=20, max_bytes=10), dict(rank_by="logical"), dict(delete=True)]
        replies = run(*(duplicates(i, path=self.path, **b) for i, b in enumerate(bad)),
                      call(10, path=self.path, min_bytes=1), duplicates(11, path=self.path))
        for i in [*range(len(bad)), 10]:
            self.assertTrue(replies[i]["result"]["isError"])
        self.assertEqual(result(replies[11])["groups"], [])

    def test_duplicates_by_file_suffix(self):
        data = os.urandom(65536)
        for name in ("local.mp4", "else.MP4", "unrelated.bin", "skip.mp4.tmp"):
            (self.root / name).write_bytes(data)
        replies = run(duplicates(1, path=self.path, min_bytes=1, suffix=".mp4"),
                      duplicates(2, path=self.path, suffix=""),
                      duplicates(3, path=self.path, suffix="folder/name"),
                      duplicates(4, path=self.path, suffix=1),
                      duplicates(5, path=self.path, suffix="a\0b"),
                      call(6, path=self.path, suffix=".mp4"))
        d = result(replies[1])
        self.assertEqual(d["hashed_files"], 2)
        self.assertEqual(d["groups"][0]["copies"], 2)
        self.assertEqual(d["potential_savings_bytes"], len(data))
        for i in range(2, 7):
            self.assertTrue(replies[i]["result"]["isError"])

    def test_accented_suffix_matches_composed_and_decomposed_names(self):
        data = os.urandom(65536)
        composed, decomposed = "caf\u00e9.mp4", "cafe\u0301.mp4"
        (self.root / ("one " + composed)).write_bytes(data)
        (self.root / ("two " + decomposed)).write_bytes(data)
        (self.root / "cafe.mp4").write_bytes(data)
        for suffix in (composed, decomposed):
            d = result(run(duplicates(1, path=self.path, min_bytes=1, suffix=suffix))[1])
            self.assertEqual(d["hashed_files"], 2)
            self.assertEqual(d["duplicate_groups"], 1)

    def test_stops_when_the_client_is_gone(self):
        # One long scan: clones cost no space, but each is read in full.
        first = self.root / "0"
        first.write_bytes(os.urandom(2**20) * 256)
        for i in range(1, 300):
            subprocess.run(["/bin/cp", "-c", first, self.root / str(i)], check=True)
        server = subprocess.Popen([APP], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.addCleanup(server.kill)
        server.stdin.write(duplicates(1, path=self.path, timeout_seconds=7200) + "\n")
        server.stdin.close()
        server.stdout.close()
        start = time.monotonic()
        server.wait(timeout=60)
        self.assertLess(time.monotonic() - start, 3)

    def test_duplicate_sparse_and_partial(self):
        for name in ("left", "right"):
            with (self.root / name).open("wb") as file:
                file.truncate(2**30)
        locked = self.root / "no-access"
        locked.mkdir()
        locked.chmod(0)
        self.addCleanup(locked.chmod, stat.S_IRWXU)
        r = result(run(duplicates(1, path=self.path))[1])
        self.assertEqual(r["skipped_special_files"], 2)
        self.assertEqual(r["hashed_bytes"], 0)
        self.assertEqual(r["groups"], [])
        if not os.access(locked, os.R_OK):
            self.assertTrue(r["partial"])
            self.assertEqual(r["errors"], 1)

    def test_changed_clone_and_cancellation(self):
        a = self.root / "a"
        data = os.urandom(2**20)
        a.write_bytes(data)
        b = self.root / "b"
        subprocess.run(["/bin/cp", "-c", a, b], check=True)
        with b.open("r+b") as f:
            f.seek(70000)
            f.write(bytes([data[70000] ^ 1]))
        r = result(run(duplicates(1, path=self.path))[1])
        self.assertEqual(r["duplicate_groups"], 0)
        for i in range(1000):
            (self.root / str(i)).touch()
        replies = run(duplicates(1, path=self.path), request("notifications/cancelled", requestId=1),
                      request("ping", 2), duplicates(3, path=self.path))
        self.assertEqual(set(replies), {2, 3})
        self.assertFalse(result(replies[3])["partial"])

    def test_multiple_batches_ties_and_cancellation(self):
        for i in range(1100):
            (self.root / ("equal-%04d-" % i + "a" * 50)).touch()
        replies = run(call(1, path=self.path, limit=50), request("notifications/cancelled", requestId=1),
                      request("ping", 2), call(3, path=self.path, limit=3))
        self.assertEqual(set(replies), {2, 3})
        data = result(replies[3])
        self.assertEqual(data["files"], 1100)
        self.assertEqual([item["path"] for item in data["children"]], sorted(map(str, self.root.iterdir()))[:3])


if __name__ == "__main__":
    unittest.main()
