"""Integration checks with the real executable. Python 3, no dependencies."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

APP = Path(sys.argv.pop(1)).absolute()


def request(method, rid=None, **params):
    message = dict(jsonrpc="2.0", method=method, params=params)
    if rid is not None:
        message["id"] = rid
    return json.dumps(message)


def call(rid, **args):
    return request("tools/call", rid, name="disk_usage", arguments=args)


def run(*messages):
    process = subprocess.run([APP, "--mcp"], input="\n".join(messages) + "\n",
                             capture_output=True, text=True, timeout=15, check=True)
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
        self.assertEqual([t["name"] for t in tools], ["disk_overview", "disk_usage"])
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
