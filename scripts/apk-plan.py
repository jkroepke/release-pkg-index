"""Plans the apk v3 indexes of one repository, for scripts/apk-index.sh.

    apk-plan.py <assets file> <packages file> <server url> <owner/repo>

<assets file>: "<tag> <file> <url> <asset id> <size>" lines.
<packages file>: "<asset id> <name> <version> <arch>" lines.

Prints, per architecture, "spec <arch> <pkgname-spec>" and for every package of the
index "pkg <arch> <asset id> <path> <size>", where <path> is the download URL that the
spec gives, which mkndx also takes as the file path. The spec of an architecture is the
one most of its packages fit; the others are left out with a warning. So are packages
whose name is none of ALLOWED_NAMES (separated by spaces, * for any characters), if set.
"""

import collections
import fnmatch
import os
import re
import sys

assets_file, packages_file, server, repo = sys.argv[1:5]
base = f"{server.rstrip('/')}/{repo}/releases/download/"
# build.sh allows only names and * in them.
allowed = os.environ.get("ALLOWED_NAMES", "").split()

assets = {}
with open(assets_file) as f:
    for line in f:
        tag, file, _url, asset_id, size = line.split()
        assets[asset_id] = (tag, file, size)


def spec_of(tag, file, name, version):
    """The pkgname-spec that gives this asset's URL, or None."""
    if not file.startswith(name) or len(file) == len(name) or file[len(name)] not in "_-.":
        return None
    if version not in tag:
        return None
    tag_t = tag.replace(version, "${version}", 1)
    rest = file[len(name):].replace(version, "${version}", 1)
    return f"{base}{tag_t}/${{name}}{rest}"


by_arch = collections.defaultdict(list)
refused = kept = 0
with open(packages_file) as f:
    for line in f:
        asset_id, name, version, arch = line.split()
        if asset_id not in assets:
            continue
        tag, file, size = assets[asset_id]
        if allowed and not any(fnmatch.fnmatchcase(name, p) for p in allowed):
            print(f"::warning::{file} ({tag}): the package {name} is not one of the names "
                  f"{repo} may contribute ({', '.join(allowed)}), leaving it out", file=sys.stderr)
            refused += 1
            continue
        kept += 1
        if arch == "noarch":
            print(f"::warning::{file} ({tag}): noarch packages are not indexed", file=sys.stderr)
            continue
        # The architecture comes from the package and becomes a directory of the site.
        if not re.fullmatch(r"[A-Za-z0-9_]+", arch):
            print(f"::warning::{file} ({tag}): architecture {arch!r} is not a plain name, left out",
                  file=sys.stderr)
            continue
        spec = spec_of(tag, file, name, version)
        if spec is None:
            print(f"::warning::{file} ({tag}): the tag and file name don't follow from "
                  f"name {name} and version {version}, left out", file=sys.stderr)
            continue
        by_arch[arch].append((spec, asset_id, f"{base}{tag}/{file}", size))

# As none_left in build.sh.
if refused and not kept:
    sys.exit(f"::error::{repo}: the package checks left out every .apk package, see the warnings "
             "above; correct the package names, or leave the format out of formats")

for arch in sorted(by_arch):
    pkgs = by_arch[arch]
    spec = collections.Counter(p[0] for p in pkgs).most_common(1)[0][0]
    print(f"spec {arch} {spec}")
    for p_spec, asset_id, url, size in pkgs:
        if p_spec != spec:
            print(f"::warning::{url}: does not fit {spec}, left out", file=sys.stderr)
            continue
        print(f"pkg {arch} {asset_id} {url} {size}")
