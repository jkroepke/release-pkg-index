"""Prints the packages of an RPM repository as "<name> <version>-<release> <arch>" lines.

    rpm-packages.py <repodata directory>

It reads the primary metadata that repomd.xml lists, which createrepo_c compresses with
gzip, xz, bzip2 or zstd depending on its version. zstd needs Python 3.14 or the zstd
command.
"""

import bz2
import gzip
import io
import lzma
import os
import subprocess
import sys
import xml.etree.ElementTree as ET

repodata = sys.argv[1]
repo_ns = {"r": "http://linux.duke.edu/metadata/repo"}
common_ns = {"c": "http://linux.duke.edu/metadata/common"}


def read(path):
    with open(path, "rb") as f:
        data = f.read()
    if path.endswith(".gz"):
        return gzip.decompress(data)
    if path.endswith(".xz"):
        return lzma.decompress(data)
    if path.endswith(".bz2"):
        return bz2.decompress(data)
    if path.endswith(".zst"):
        try:
            from compression import zstd
        except ImportError:
            return subprocess.run(["zstd", "-dc"], input=data, capture_output=True,
                                  check=True).stdout
        return zstd.decompress(data)
    return data


root = ET.parse(os.path.join(repodata, "repomd.xml")).getroot()
for data in root.findall("r:data", repo_ns):
    if data.get("type") != "primary":
        continue
    href = data.find("r:location", repo_ns).get("href")
    # The href is relative to the repository, the directory above repodata/.
    path = os.path.join(os.path.dirname(os.path.normpath(repodata)), href)
    primary = ET.parse(io.BytesIO(read(path))).getroot()
    for pkg in primary.findall("c:package", common_ns):
        v = pkg.find("c:version", common_ns)
        print(pkg.find("c:name", common_ns).text, v.get("ver") + "-" + v.get("rel"),
              pkg.find("c:arch", common_ns).text)
