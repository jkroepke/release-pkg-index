#!/usr/bin/env bash
# Installs the packages of one repository from the indexes scripts/build.sh wrote, in
# containers: the newest version the container can install, then the oldest one, so the
# index has to carry every release.
#
#   scripts/smoke-test.sh <site> <apt-out> <id>
#
# A local server stands in for GitHub Pages and github.com: it serves <site> under
# /pages/ and the APT index where the APT mode puts it, and redirects everything else to
# github.com. So apt, dnf and apk read the new indexes, signed with this run's key, and
# still download the packages from the real release assets. (The download URLs of an apk
# index are part of the signed index, so apk goes to github.com directly.)
#
# Environment: the variables of scripts/build.sh, and
#   DEB_IMAGES  container images for the APT test, separated by whitespace
#               (default docker.io/library/debian:trixie; empty skips it)
#   RPM_IMAGES  container images for the RPM test, with dnf or zypper
#               (default registry.fedoraproject.org/fedora:43; empty skips it)
#   APK_IMAGES  container images with apk-tools 3 for the apk test
#               (default docker.io/library/alpine:3.23; empty skips it)
#   APK_KEY_NAME  file name of the apk public key on the site, apk/<name>
#   COMMAND     shell command run after each install, with $PACKAGE set
#               (default: "$PACKAGE" --version; empty runs nothing)
#   DOCKER_ARGS more docker run arguments, separated by whitespace, for example to set a
#               proxy (optional)
set -euo pipefail
shopt -s nullglob

usage="usage: scripts/smoke-test.sh <site> <apt-out> <id>"
site="$(realpath "${1:?${usage}}")"
apt_out="$(realpath -m "${2:?${usage}}")"
id="${3:?${usage}}"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
owner="${repository%%/*}"
name="${repository#*/}"
apt_mode="${APT_MODE:-mirror}"
apt_release_prefix="${APT_RELEASE_PREFIX:-apt-}"
branch="${PAGES_BRANCH:-gh-pages}"
pages_url="${PAGES_URL:-https://${owner,,}.github.io/${name}}"
pages_url="${pages_url%/}"
deb_images="${DEB_IMAGES-docker.io/library/debian:trixie}"
rpm_images="${RPM_IMAGES-registry.fedoraproject.org/fedora:43}"
apk_images="${APK_IMAGES-docker.io/library/alpine:3.23}"
command="${COMMAND-\"\$PACKAGE\" --version}"
read -ra docker_args <<<"${DOCKER_ARGS:-}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
port="${SMOKE_TEST_PORT:-8780}"
work="$(mktemp -d)"
trap 'kill "${server}" 2>/dev/null || true; rm -rf "${work}"' EXIT

local_url="http://127.0.0.1:${port}"
root="${work}/root"
mkdir -p "${root}"
ln -s "${site}" "${root}/pages"
case "${apt_mode}" in
release-assets)
  mkdir -p "${root}/${owner}/${name}/releases/download"
  ln -s "${apt_out}/${id}" "${root}/${owner}/${name}/releases/download/${apt_release_prefix}${id}"
  ;;
pages-raw)
  # github.com redirects /raw/ to raw.githubusercontent.com, which serves the branch.
  mkdir -p "${root}/${owner}/${name}/raw"
  ln -s "${site}" "${root}/${owner}/${name}/raw/${branch}"
  ;;
mirror)
  mkdir -p "${root}/mirrors"
  ;;
esac

cat >"${work}/server.py" <<'EOF'
import http.server, os, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        if not os.path.exists(self.translate_path(self.path)):
            self.send_response(302)
            self.send_header("Location", "https://github.com" + self.path)
            self.end_headers()
            return None
        return super().send_head()
os.chdir(sys.argv[1])
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Handler).serve_forever()
EOF
python3 -I "${work}/server.py" "${root}" "${port}" 2>/dev/null &
server=$!
for _ in $(seq 50); do
  curl --silent --output /dev/null "${local_url}/pages/gpg.asc" && break
  sleep 0.1
done

# The published files, pointed at the local server.
localize() {
  sed "s#${pages_url}/#${local_url}/pages/#g; s#https://github.com/#${local_url}/#g" "$@"
}

if [[ -n "${deb_images}" && -s "${apt_out}/${id}/Packages" ]]; then
  if [[ "${apt_mode}" == mirror ]]; then
    localize "${site}/apt/${id}/mirrors.txt" >"${root}/mirrors/${id}.txt"
    sed "s#^URIs: .*#URIs: mirror+${local_url}/mirrors/${id}.txt#" "${site}/apt/${id}.sources" \
      >"${work}/${id}.sources"
  else
    localize "${site}/apt/${id}.sources" >"${work}/${id}.sources"
  fi
  # "<package> <version>" lines, newest first.
  awk '$1 == "Package:" { p = $2 } $1 == "Version:" { print p, $2 }' "${apt_out}/${id}/Packages" |
    sort -u | sort -k1,1 -k2,2Vr >"${work}/versions"
  for image in ${deb_images}; do
    echo "::group::${id}: apt in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.sources:/etc/apt/sources.list.d/${id}.sources:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-apt.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi

if [[ -n "${rpm_images}" && -s "${site}/rpm/${id}/repodata/repomd.xml" ]]; then
  localize "${site}/rpm/${id}.repo" >"${work}/${id}.repo"
  # "<package> <version>-<release>" lines, newest first; rpm versions carry no epoch here.
  python3 -I - "${site}/rpm/${id}/repodata" >"${work}/rpm-versions" <<'EOF'
import glob, gzip, sys, xml.etree.ElementTree as ET
ns = {"c": "http://linux.duke.edu/metadata/common"}
for path in glob.glob(sys.argv[1] + "/*primary.xml.gz"):
    for pkg in ET.parse(gzip.open(path)).getroot().findall("c:package", ns):
        v = pkg.find("c:version", ns)
        print(pkg.find("c:name", ns).text, v.get("ver") + "-" + v.get("rel"))
EOF
  sort -u "${work}/rpm-versions" | sort -k1,1 -k2,2Vr >"${work}/versions"
  for image in ${rpm_images}; do
    echo "::group::${id}: rpm in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.repo:/etc/yum.repos.d/${id}.repo:ro" \
      -v "${work}/${id}.repo:/etc/zypp/repos.d/${id}.repo:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-rpm.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi

apk_arch="$(uname -m)"
if [[ -n "${apk_images}" && -s "${site}/apk/${id}/${apk_arch}/Packages.adb" ]]; then
  localize "${site}/apk/${id}.list" >"${work}/${id}.list"
  # "<package> <version>" lines of this architecture's index, newest first.
  awk 'NR == FNR { ids[$1] = 1; next } $1 in ids { print $2, $3 }' \
    "${site}/apk/${id}/${apk_arch}/packages.txt" "${site}/apk/${id}/packages.txt" |
    sort -u | sort -k1,1 -k2,2Vr >"${work}/versions"
  for image in ${apk_images}; do
    echo "::group::${id}: apk in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.list:/etc/apk/repositories.d/${id}.list:ro" \
      -v "${site}/apk/${APK_KEY_NAME:?APK_KEY_NAME is required}:/etc/apk/keys/${APK_KEY_NAME}:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-apk.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi
