"""Tests of scripts/publish.py against a fake GitHub API, with the standard library only.

    python3 -m unittest discover -s test

Each test makes a git checkout of a Pages branch, starts a fake REST and GraphQL API on
localhost and runs publish.py in this process, so the waits between attempts can be
skipped.
"""

import base64
import contextlib
import hashlib
import http.server
import io
import json
import os
import pathlib
import runpy
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "scripts" / "publish.py"
REPOSITORY = "example/packages"
BRANCH = "gh-pages"


class FakeGitHub(http.server.ThreadingHTTPServer):
    """The endpoints publish.py uses. graphql_answers holds what the next mutations do:
    "ok", "502" (nothing committed), "502-landed" (committed, then a 502), or a GraphQL
    error type."""

    def __init__(self, head=None):
        super().__init__(("127.0.0.1", 0), Handler)
        self.head = head
        self.commits = {}
        self.mutations = []
        self.rest_writes = []
        self.graphql_answers = []
        self.tree = []

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}"

    def commit(self, parent, headline, additions=(), deletions=()):
        oid = hashlib.sha1(f"{parent} {headline} {len(self.commits)}".encode()).hexdigest()
        self.commits[oid] = {
            "parents": [parent] if parent else [],
            "message": headline,
            "additions": {a["path"]: base64.b64decode(a["contents"]) for a in additions},
            "deletions": [d["path"] for d in deletions],
        }
        self.head = oid
        return oid

    def history(self):
        """The commits on the branch, oldest first."""
        out, sha = [], self.head
        while sha:
            out.append(self.commits[sha])
            parents = self.commits[sha]["parents"]
            sha = parents[0] if parents and parents[0] in self.commits else None
        return out[::-1]


class Handler(http.server.BaseHTTPRequestHandler):
    server: FakeGitHub

    def log_message(self, *args):
        pass

    def answer(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        prefix = f"/repos/{REPOSITORY}/git/"
        if self.path == f"{prefix}ref/heads/{BRANCH}":
            return self.answer(200, {"object": {"sha": self.server.head}})
        if self.path.startswith(f"{prefix}commits/"):
            commit = self.server.commits.get(self.path.rsplit("/", 1)[1])
            if commit:
                return self.answer(200, {
                    "parents": [{"sha": p} for p in commit["parents"]],
                    "message": commit["message"],
                    "html_url": "https://example.invalid/commit",
                })
        return self.answer(404, {"message": "Not Found"})

    def do_POST(self):
        assert self.headers["Authorization"] == "Bearer test-token"
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        server = self.server
        if self.path == "/graphql":
            inputs = body["variables"]["input"]
            server.mutations.append(inputs)
            answer = server.graphql_answers.pop(0) if server.graphql_answers else "ok"
            if answer == "502":
                return self.answer(502, {"message": "Bad Gateway"})
            if answer not in ("ok", "502-landed"):
                return self.answer(200, {"errors": [{"type": answer, "message": answer}]})
            if inputs["expectedHeadOid"] != server.head:
                return self.answer(200, {"errors": [{"type": "STALE_DATA", "message": "moved"}]})
            oid = server.commit(server.head, inputs["message"]["headline"],
                                inputs["fileChanges"]["additions"],
                                inputs["fileChanges"]["deletions"])
            if answer == "502-landed":
                return self.answer(502, {"message": "Bad Gateway"})
            return self.answer(200, {"data": {"createCommitOnBranch": {"commit": {
                "oid": oid, "url": f"https://example.invalid/{oid}"}}}})
        prefix = f"/repos/{REPOSITORY}/git/"
        server.rest_writes.append((self.path, body))
        if self.path == f"{prefix}trees":
            server.tree = body["tree"]
            return self.answer(201, {"sha": "tree"})
        if self.path == f"{prefix}commits":
            oid = server.commit(None, body["message"],
                                [{"path": t["path"],
                                  "contents": base64.b64encode(t["content"].encode()).decode()}
                                 for t in server.tree])
            server.head = None
            return self.answer(201, {"sha": oid})
        if self.path == f"{prefix}refs":
            server.head = body["sha"]
            return self.answer(201, {"ref": body["ref"]})
        return self.answer(404, {"message": "Not Found"})


def git(checkout, *args):
    return subprocess.run(["git", "-C", checkout, *args], check=True, capture_output=True,
                          text=True).stdout.strip()


def write(checkout, path, content):
    file = pathlib.Path(checkout, path)
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_bytes(content if isinstance(content, bytes) else content.encode())


class PublishTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.checkout = self.tmp.name
        git(self.checkout, "init", "--quiet", "--initial-branch", BRANCH)
        git(self.checkout, "config", "user.name", "test")
        git(self.checkout, "config", "user.email", "test@example.invalid")
        git(self.checkout, "config", "commit.gpgsign", "false")

    def tearDown(self):
        if hasattr(self, "server"):
            self.server.shutdown()
            self.server.server_close()
        self.tmp.cleanup()

    def start(self, head):
        self.server = FakeGitHub(head)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def commit_checkout(self, files):
        for path, content in files.items():
            write(self.checkout, path, content)
        git(self.checkout, "add", "--all")
        git(self.checkout, "commit", "--quiet", "-m", "base")
        return git(self.checkout, "rev-parse", "HEAD")

    def publish(self, limit=None):
        """Runs publish.py; returns its output and exit code (None: it ran to the end)."""
        env = {
            "GITHUB_REPOSITORY": REPOSITORY,
            "PAGES_BRANCH": BRANCH,
            "GH_TOKEN": "test-token",
            "GITHUB_API_URL": self.server.url,
            "GITHUB_GRAPHQL_URL": f"{self.server.url}/graphql",
            "GITHUB_SHA": "abc123",
            "RELEASE_PKG_INDEX_COMMIT_BYTES": str(limit or ""),
            "no_proxy": "127.0.0.1",
            "NO_PROXY": "127.0.0.1",
        }
        out = io.StringIO()
        code = None
        with (mock.patch.dict(os.environ, env),
              mock.patch("sys.argv", [str(SCRIPT), self.checkout]),
              mock.patch("time.sleep") as sleep,
              contextlib.redirect_stdout(out)):
            try:
                runpy.run_path(str(SCRIPT), run_name="__main__")
            except SystemExit as e:
                code = e.code
        self.sleeps = sleep.call_count
        return out.getvalue(), code

    def test_up_to_date(self):
        head = self.commit_checkout({"gpg.asc": "key"})
        self.start(head)
        out, code = self.publish()
        self.assertEqual(code, 0)
        self.assertIn("is up to date", out)
        self.assertEqual(self.server.mutations, [])

    def test_one_commit(self):
        head = self.commit_checkout({"gpg.asc": "key", "apt/demo/Packages": "old", "old": "x"})
        write(self.checkout, "apt/demo/Packages", "new")
        write(self.checkout, "apt/demo/by-hash/SHA512/" + "a" * 128, "new")
        os.remove(os.path.join(self.checkout, "old"))
        self.start(head)
        out, code = self.publish()
        self.assertIsNone(code, out)
        [commit] = self.server.history()
        self.assertEqual(commit["parents"], [head])
        self.assertEqual(commit["message"], f"Update package indices from {REPOSITORY}@abc123")
        self.assertEqual(commit["additions"], {
            "apt/demo/Packages": b"new",
            "apt/demo/by-hash/SHA512/" + "a" * 128: b"new",
        })
        self.assertEqual(commit["deletions"], ["old"])

    def test_split_puts_immutable_files_first(self):
        head = self.commit_checkout({"gpg.asc": "key", "rpm/demo/repodata/repomd.xml": "old"})
        immutable = {
            "apt/demo/by-hash/SHA512/" + "a" * 128: b"a" * 90,
            "apt/demo/releases/v1.0.0.Packages": b"b" * 90,
            "apt/tools/sources/demo/v1.0.0.Packages": b"g" * 90,
            "rpm/demo/snapshots/0123456789abcdef/repodata/repomd.xml": b"c" * 90,
            "rpm/demo/repodata/" + "d" * 64 + "-primary.xml.zst": b"d" * 90,
        }
        mutable = {"apt/demo/Packages": b"e" * 30, "rpm/demo/repodata/repomd.xml": b"f" * 30}
        for path, content in {**immutable, **mutable}.items():
            write(self.checkout, path, content)
        os.remove(os.path.join(self.checkout, "gpg.asc"))
        self.start(head)
        # 90 bytes are 120 in base64, 30 bytes 40: one immutable file per commit, and the
        # last one also takes the mutable files and the deletion.
        out, code = self.publish(limit=200)
        self.assertIsNone(code, out)
        history = self.server.history()
        self.assertEqual(len(history), 5, out)
        self.assertIn("in 5 commits", out)
        self.assertNotIn("::warning::", out)
        for number, commit in enumerate(history, 1):
            self.assertTrue(commit["message"].endswith(f" ({number}/5)"), commit["message"])
        added = [path for commit in history for path in commit["additions"]]
        self.assertCountEqual(added, [*immutable, *mutable])
        for commit in history[:-1]:
            self.assertLessEqual(set(commit["additions"]), set(immutable))
            self.assertEqual(commit["deletions"], [])
        self.assertLessEqual(set(mutable), set(history[-1]["additions"]))
        self.assertEqual(history[-1]["deletions"], ["gpg.asc"])
        # Every commit builds on the one before, starting at the checkout's HEAD.
        self.assertEqual(history[0]["parents"], [head])
        heads = [m["expectedHeadOid"] for m in self.server.mutations]
        self.assertEqual(heads[0], head)
        self.assertEqual(len(set(heads)), 5)

    def test_new_branch(self):
        write(self.checkout, "gpg.asc", "key")
        write(self.checkout, "apt/demo/Packages", "index")
        self.start(None)
        out, code = self.publish()
        self.assertIsNone(code, out)
        self.assertIn(f"created {BRANCH}", out)
        first, second = self.server.history()
        # The branch starts with gpg.asc alone, committed through the REST API.
        self.assertEqual(first["additions"], {"gpg.asc": b"key"})
        self.assertEqual(first["parents"], [])
        refs = [body for path, body in self.server.rest_writes if path.endswith("/git/refs")]
        self.assertEqual(refs[0]["ref"], f"refs/heads/{BRANCH}")
        self.assertIn("apt/demo/Packages", second["additions"])

    def test_retries_after_a_server_error(self):
        head = self.commit_checkout({"gpg.asc": "key"})
        write(self.checkout, "apt/demo/Packages", "index")
        self.start(head)
        self.server.graphql_answers = ["502", "NOT_FOUND", "ok"]
        out, code = self.publish()
        self.assertIsNone(code, out)
        self.assertEqual(len(self.server.mutations), 3)
        self.assertEqual(len(self.server.history()), 1)
        self.assertEqual(self.sleeps, 2)

    def test_error_after_the_commit_landed(self):
        head = self.commit_checkout({"gpg.asc": "key"})
        write(self.checkout, "apt/demo/Packages", "index")
        self.start(head)
        self.server.graphql_answers = ["502-landed"]
        out, code = self.publish()
        self.assertIsNone(code, out)
        # The look at the branch finds the commit: no second try, no second commit.
        self.assertEqual(len(self.server.mutations), 1)
        [commit] = self.server.history()
        self.assertEqual(commit["parents"], [head])

    def test_branch_moved_by_someone_else(self):
        head = self.commit_checkout({"gpg.asc": "key"})
        write(self.checkout, "apt/demo/Packages", "index")
        self.start(head)
        self.server.commit(head, "someone else")
        out, code = self.publish()
        self.assertIn("failed 5 times", str(code))
        self.assertEqual(len(self.server.mutations), 5)
        self.assertEqual(len(self.server.history()), 1)

    def test_fatal_error_stops(self):
        head = self.commit_checkout({"gpg.asc": "key"})
        write(self.checkout, "apt/demo/Packages", "index")
        self.start(head)
        self.server.graphql_answers = ["FORBIDDEN"]
        out, code = self.publish()
        self.assertIn("FORBIDDEN", str(code))
        self.assertEqual(len(self.server.mutations), 1)
        self.assertEqual(self.sleeps, 0)


if __name__ == "__main__":
    unittest.main()
