"""Publishes the Pages branch checkout as commits that GitHub creates and signs.

    publish.py <branch checkout>

The changes of the checkout (added, changed and deleted files against its HEAD) go to the
branch through the GraphQL mutation createCommitOnBranch, so every commit is made and
signed by GitHub, shows as Verified, and passes a rule that requires signed commits. Its
expectedHeadOid makes a commit fail when the branch moved since the checkout.

The request size of the mutation is limited (GitHub doesn't say how far; the contents go
base64-encoded), so a large change becomes several commits: first the files whose names
never change their contents (by-hash, snapshots, the hashed repodata files, the
per-release caches), then the rest with the deletions, so Pages never serves an index
whose files are missing. A branch that doesn't exist yet starts with a commit of one file
through the REST API (GitHub signs it too): createCommitOnBranch needs the branch, and
GraphQL's createRef a commit.

Environment:
  GITHUB_REPOSITORY   owner/name (required)
  PAGES_BRANCH        the branch (default gh-pages)
  GH_TOKEN            token with contents: write (required)
  GITHUB_API_URL, GITHUB_GRAPHQL_URL, GITHUB_SHA   set by GitHub Actions
  RELEASE_PKG_INDEX_COMMIT_BYTES  base64 bytes per commit (default 20000000), for tests
"""

import base64
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

checkout = sys.argv[1]
repository = os.environ["GITHUB_REPOSITORY"]
branch = os.environ.get("PAGES_BRANCH") or "gh-pages"
token = os.environ["GH_TOKEN"]
api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
graphql_url = os.environ.get("GITHUB_GRAPHQL_URL", f"{api_url}/graphql")
limit = int(os.environ.get("RELEASE_PKG_INDEX_COMMIT_BYTES") or 20_000_000)
message = f"Update package indices from {repository}@{os.environ.get('GITHUB_SHA', 'local')}"

# Files whose path changes with their contents: written once, never changed.
IMMUTABLE = re.compile(r"(^|/)(by-hash|snapshots|releases)/|(^|/)repodata/[0-9a-f]{64}-")


def git(*args):
    return subprocess.run(["git", "-C", checkout, *args], check=True, capture_output=True,
                          text=True).stdout


def request(url, body, method="POST"):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method=method, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=300) as response:
            return json.load(response)
    except urllib.error.HTTPError as e:
        sys.exit(f"::error::{method} {url}: {e.code} {e.read().decode(errors='replace')[:2000]}")


def rest(path, body):
    return request(f"{api_url}/repos/{repository}/{path}", body)


def contents(path):
    full = os.path.join(checkout, path)
    if os.path.islink(full):
        sys.exit(f"::error::{path} is a symbolic link, which a commit through the API can't hold")
    with open(full, "rb") as f:
        return base64.b64encode(f.read()).decode()


git("add", "--all")
head = subprocess.run(["git", "-C", checkout, "rev-parse", "--verify", "--quiet", "HEAD"],
                      capture_output=True, text=True, check=False).stdout.strip()
if head:
    changes = git("diff", "--cached", "--name-status", "--no-renames", "-z", head).split("\0")
    pairs = list(zip(changes[0::2], changes[1::2]))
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
for number, (files, deletions) in enumerate(commits, 1):
    headline = message if len(commits) == 1 else f"{message} ({number}/{len(commits)})"
    result = request(graphql_url, {"query": mutation, "variables": {"input": {
        "branch": {"repositoryNameWithOwner": repository, "branchName": branch},
        "message": {"headline": headline},
        "expectedHeadOid": head,
        "fileChanges": {
            "additions": [{"path": p, "contents": d} for p, d in files],
            "deletions": [{"path": p} for p in deletions],
        },
    }}})
    if result.get("errors"):
        sys.exit(f"::error::createCommitOnBranch: {json.dumps(result['errors'])}")
    commit = result["data"]["createCommitOnBranch"]["commit"]
    head = commit["oid"]
    print(f"{commit['url']}: {len(files)} files, {len(deletions)} deletions")
