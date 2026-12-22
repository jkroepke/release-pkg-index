"""Publishes the Pages branch checkout as commits that GitHub creates and signs.

    publish.py <branch checkout>

The changes of the checkout (added, changed and deleted files against its HEAD) go to the
branch through the GraphQL mutation createCommitOnBranch, so every commit is made and
signed by GitHub, shows as Verified, and passes a rule that requires signed commits. Its
expectedHeadOid makes a commit fail when the branch moved since the checkout.

GitHub gives a request about 10 seconds: in a test, requests of up to 31 MB (with the
contents base64-encoded) went through, from 36 MB on most ended in a 504, which commits
nothing. So a change of more than 10 MB becomes several commits: first the files whose
names never change their contents (by-hash, snapshots, the hashed repodata files, the
per-release caches), then the rest with the deletions, so Pages never serves an index
whose files are missing. A branch that doesn't exist yet starts with a commit of one file
through the REST API (GitHub signs it too): createCommitOnBranch needs the branch, and
GraphQL's createRef a commit.

A commit that fails (a 5xx answer, a dropped connection, or a GraphQL error such as a
branch that a lagging replica doesn't know yet) is tried again, after a look at the
branch: if it moved to a commit with this commit's message on top of the expected head,
the commit went through despite the error. A replica can show the branch before that
commit for a moment; then the next try fails on expectedHeadOid, which commits nothing,
and the look after it finds the commit.

Environment:
  GITHUB_REPOSITORY   owner/name (required)
  PAGES_BRANCH        the branch (default gh-pages)
  GH_TOKEN            token with contents: write (required)
  GITHUB_API_URL, GITHUB_GRAPHQL_URL, GITHUB_SHA   set by GitHub Actions
  RELEASE_PKG_INDEX_COMMIT_BYTES  base64 bytes per commit (default 10000000), for tests
"""

import base64
import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

checkout = sys.argv[1]
repository = os.environ["GITHUB_REPOSITORY"]
branch = os.environ.get("PAGES_BRANCH") or "gh-pages"
token = os.environ["GH_TOKEN"]
api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
graphql_url = os.environ.get("GITHUB_GRAPHQL_URL", f"{api_url}/graphql")
limit = int(os.environ.get("RELEASE_PKG_INDEX_COMMIT_BYTES") or 10_000_000)
message = f"Update package indices from {repository}@{os.environ.get('GITHUB_SHA', 'local')}"

# Files whose path changes with their contents: written once, never changed.
# releases/ and, with name, sources/ are the per-release caches, which no client reads.
IMMUTABLE = re.compile(r"(^|/)(apt|rpm)/[^/]+/(by-hash|snapshots|releases|sources)/"
                       r"|(^|/)repodata/[0-9a-f]{64}-")


def git(*args):
    return subprocess.run(["git", "-C", checkout, *args], check=True, capture_output=True,
                          text=True).stdout


class ServerError(Exception):
    pass


def request(url, body=None, method="POST", fatal=True):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=300) as response:
            return json.load(response)
    except urllib.error.HTTPError as e:
        text = f"{method} {url}: {e.code} {e.read().decode(errors='replace')[:2000]}"
        if e.code >= 500 or not fatal:
            raise ServerError(text) from e
        sys.exit(f"::error::{text}")
    except (OSError, http.client.HTTPException) as e:
        # A dropped connection or a timeout: the request may have gone through or not.
        raise ServerError(f"{method} {url}: {e}") from e


def rest(path, body):
    try:
        return request(f"{api_url}/repos/{repository}/{path}", body)
    except ServerError as e:
        sys.exit(f"::error::{e}")


def contents(path):
    full = os.path.join(checkout, path)
    if os.path.islink(full):
        sys.exit(f"::error::{path} is a symbolic link, which a commit through the API can't hold")
    with open(full, "rb") as f:
        return base64.b64encode(f.read()).decode()


# --force: a .gitignore on the branch must not keep files of the site out.
git("add", "--all", "--force")
head = subprocess.run(["git", "-C", checkout, "rev-parse", "--verify", "--quiet", "HEAD"],
                      capture_output=True, text=True, check=False).stdout.strip()
if head:
    changes = git("diff", "--cached", "--name-status", "--no-renames", "-z", head).split("\0")
    pairs = list(zip(changes[0::2], changes[1::2], strict=False))
    added = sorted(p for s, p in pairs if s != "D")
    deleted = sorted(p for s, p in pairs if s == "D")
else:
    added = sorted(p for p in git("ls-files", "-z").split("\0") if p)
    deleted = []
if not added and not deleted:
    print(f"{branch} is up to date")
    sys.exit(0)

if not head:
    # The branch is new: one commit with a single file of the site, through the REST API.
    first = next(p for p in added if p.endswith("gpg.asc"))
    with open(os.path.join(checkout, first)) as f:
        text = f.read()
    tree = rest("git/trees", {"tree": [
        {"path": first, "mode": "100644", "type": "blob", "content": text}]})["sha"]
    head = rest("git/commits", {"message": message, "tree": tree, "parents": []})["sha"]
    rest("git/refs", {"ref": f"refs/heads/{branch}", "sha": head})
    print(f"created {branch} at {head}")

# Commits of up to <limit> bytes of contents: the immutable files first, the rest last.
immutable = [p for p in added if IMMUTABLE.search(p)]
rest_of_site = [p for p in added if not IMMUTABLE.search(p)]
commits, current, size = [], [], 0
for path in immutable:
    data = contents(path)
    if current and size + len(data) > limit:
        commits.append((current, []))
        current, size = [], 0
    current.append((path, data))
    size += len(data)
last = []
for path in rest_of_site:
    data = contents(path)
    if last and size + len(data) > limit:
        print(f"::warning::the index files of this run don't fit one commit of {limit} bytes; "
              "for a moment Pages can serve some of them before the others")
        commits.append((current + last, []))
        current, last, size = [], [], 0
    last.append((path, data))
    size += len(data)
if current or last or deleted:
    commits.append((current + last, deleted))

print(f"{len(added)} files to add or change, {len(deleted)} to delete, in {len(commits)} commits")
mutation = """mutation ($input: CreateCommitOnBranchInput!) {
  createCommitOnBranch(input: $input) { commit { oid url } }
}"""


def landed(parent, headline):
    """The commit with this headline on top of parent, if the branch points to it."""
    try:
        ref = request(f"{api_url}/repos/{repository}/git/ref/heads/{branch}", method="GET",
                      fatal=False)
        sha = ref["object"]["sha"]
        if sha == parent:
            return None
        commit = request(f"{api_url}/repos/{repository}/git/commits/{sha}", method="GET",
                         fatal=False)
    except (ServerError, KeyError, TypeError) as e:
        print(f"::warning::can't read the branch {branch}: {e}")
        return None
    if ([p["sha"] for p in commit.get("parents", [])] == [parent]
            and commit.get("message", "").split("\n")[0] == headline):
        return {"oid": sha, "url": commit.get("html_url", sha)}
    # Another commit, or an older one from a lagging replica: the next try's
    # expectedHeadOid keeps it from committing on top of anything but parent.
    print(f"::warning::{branch} is at {sha}, not at a commit of this run on top of {parent}")
    return None


# GraphQL errors that another try doesn't fix. Not NOT_FOUND: right after the first
# commit, a lagging replica may not know the branch yet.
FATAL = {"FORBIDDEN", "INSUFFICIENT_SCOPES"}
ATTEMPTS = 5
for number, (files, deletions) in enumerate(commits, 1):
    headline = message if len(commits) == 1 else f"{message} ({number}/{len(commits)})"
    body = {"query": mutation, "variables": {"input": {
        "branch": {"repositoryNameWithOwner": repository, "branchName": branch},
        "message": {"headline": headline},
        "expectedHeadOid": head,
        "fileChanges": {
            "additions": [{"path": p, "contents": d} for p, d in files],
            "deletions": [{"path": p} for p in deletions],
        },
    }}}
    commit = None
    for attempt in range(1, ATTEMPTS + 1):
        try:
            result = request(graphql_url, body)
            if not result.get("errors"):
                commit = result["data"]["createCommitOnBranch"]["commit"]
                break
            errors = result["errors"]
            if any(e.get("type") in FATAL for e in errors):
                sys.exit(f"::error::createCommitOnBranch: {json.dumps(errors)}")
            print(f"::warning::createCommitOnBranch: {json.dumps(errors)}")
        except ServerError as e:
            print(f"::warning::{e}")
        # A replica can lag behind the write: give it a moment before looking.
        time.sleep(5 * 2 ** (attempt - 1))
        commit = landed(head, headline)
        if commit:
            break
    if not commit:
        sys.exit(f"::error::createCommitOnBranch failed {ATTEMPTS} times for commit {number}")
    head = commit["oid"]
    print(f"{commit['url']}: {len(files)} files, {len(deletions)} deletions")
