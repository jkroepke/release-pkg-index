#!/usr/bin/env bash
# Installs the packages of one repository from the indexes scripts/build.sh wrote, in
# containers: the newest version whose dependencies the container resolves, then the
# oldest one, so the index has to carry every release. Only the dependency check may skip
# the newest version, with a warning; a failing download or install fails the test.
#
#   scripts/smoke-test.sh <site> <id>
#
# A local server stands in for GitHub Pages and the GitHub server: it serves <site> under
# /pages/, answers 404 for anything else there as Pages does (zypper relies on that to
# move on to the next baseurl), and redirects every other path to GITHUB_SERVER_URL
# (default https://github.com). So apt, dnf, zypper and apk read the new indices, signed
# with this run's key, and still download the packages from the real release assets. (The download URLs of an apk
# index are part of the signed index, so apk goes to the GitHub server directly.)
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
shopt -s nullglob inherit_errexit

usage="usage: scripts/smoke-test.sh <site> <id>"
site="$(realpath "${1:?${usage}}")"
id="${2:?${usage}}"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
owner="${repository%%/*}"
name="${repository#*/}"
# A repository <owner>.github.io is served at the root of the domain.
if [[ "${name,,}" == "${owner,,}.github.io" ]]; then
  pages_url="${PAGES_URL:-https://${owner,,}.github.io}"
else
  pages_url="${PAGES_URL:-https://${owner,,}.github.io/${name}}"
fi
pages_url="${pages_url%/}"
github_server="${GITHUB_SERVER_URL:-https://github.com}"
github_server="${github_server%/}"
deb_images="${DEB_IMAGES-docker.io/library/debian:trixie}"
rpm_images="${RPM_IMAGES-registry.fedoraproject.org/fedora:43}"
apk_images="${APK_IMAGES-docker.io/library/alpine:3.23}"
command="${COMMAND-\"\$PACKAGE\" --version}"
read -ra docker_args <<<"${DOCKER_ARGS:-}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
port="${SMOKE_TEST_PORT:-0}"
work="$(mktemp -d)"
trap 'kill "${server}" 2>/dev/null || true; rm -rf "${work}"' EXIT

root="${work}/root"
mkdir -p "${root}/mirrors"
ln -s "${site}" "${root}/pages"

cat >"${work}/server.py" <<'EOF'
import http.server, os, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        if not os.path.exists(self.translate_path(self.path)):
            if self.path.startswith("/pages/"):
                self.send_error(404)
                return None
            self.send_response(302)
            self.send_header("Location", os.environ["GITHUB_SERVER"] + self.path)
            self.end_headers()
            return None
        return super().send_head()
os.chdir(sys.argv[1])
server = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Handler)
# Port 0 picks a free port; the caller reads it from this file.
with open(sys.argv[3] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[3] + ".tmp", sys.argv[3])
server.serve_forever()
EOF
GITHUB_SERVER="${github_server}" python3 -I "${work}/server.py" "${root}" "${port}" "${work}/port" 2>"${work}/server.log" &
server=$!
for _ in $(seq 50); do
  [[ ! -s "${work}/port" ]] || break
  sleep 0.1
done
if [[ ! -s "${work}/port" ]]; then
  echo "::error::the local server for the smoke test did not start"
  exit 1
fi
local_url="http://127.0.0.1:$(cat "${work}/port")"
if ! curl --silent --fail --output /dev/null "${local_url}/pages/gpg.asc"; then
  echo "::error::the local server for the smoke test does not serve ${site}"
  exit 1
fi

# A smoke test with nothing to install would pass without testing anything.
no_versions() {
  if [[ ! -s "${work}/versions" ]]; then
    echo "::error::${id}: the $1 index has no package for $(uname -m)"
    exit 1
  fi
}

# The containers run the runner's architecture: only its packages and the
# architecture-independent ones are installable.
rpm_arch="$(uname -m)"
case "${rpm_arch}" in
x86_64) deb_arch=amd64 ;;
aarch64) deb_arch=arm64 ;;
armv7l) deb_arch=armhf ;;
ppc64le) deb_arch=ppc64el ;;
*) deb_arch="${rpm_arch}" ;;
esac

# The published files, pointed at the local server.
localize() {
  sed "s#${pages_url}/#${local_url}/pages/#g; s#${github_server}/#${local_url}/#g" "$@"
}

if [[ -n "${deb_images}" && -s "${site}/apt/${id}/Packages" ]]; then
  localize "${site}/apt/${id}/mirrors.txt" >"${root}/mirrors/${id}.txt"
  sed "s#^URIs: .*#URIs: mirror+${local_url}/mirrors/${id}.txt#" "${site}/apt/${id}.sources" \
    >"${work}/${id}.sources"
  # "<package> <version>" lines of this architecture, newest first.
  awk -v arch="${deb_arch}" '
    $1 == "Package:" { p = $2 } $1 == "Version:" { v = $2 } $1 == "Architecture:" { a = $2 }
    /^$/ { if (a == arch || a == "all") print p, v; p = v = a = "" }
    END { if (a == arch || a == "all") print p, v }' "${site}/apt/${id}/Packages" |
    sort -u | sort -k1,1 -k2,2Vr >"${work}/versions"
  no_versions APT
  for image in ${deb_images}; do
    echo "::group::${id}: apt in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.sources:/etc/apt/sources.list.d/${id}.sources:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-apt.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" -e IMAGE="${image}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi

if [[ -n "${rpm_images}" && -s "${site}/rpm/${id}/repodata/repomd.xml" ]]; then
  # Only Pages is local: the second mirror stays <server>/<owner>/, where
  # zypper goes after the 404 on Pages, as it does with the published .repo.
  sed "s#${pages_url}/#${local_url}/pages/#g" "${site}/rpm/${id}/mirrorlist" >"${root}/mirrors/${id}.mirrorlist"
  sed "s#^mirrorlist=.*#mirrorlist=${local_url}/mirrors/${id}.mirrorlist#; s#${pages_url}/#${local_url}/pages/#g" \
    "${site}/rpm/${id}.repo" >"${work}/${id}.repo"
  # "<package> <version>-<release>" lines of this architecture, newest first; rpm versions
  # carry no epoch here.
  python3 -I "${script_dir}/rpm-packages.py" "${site}/rpm/${id}/repodata" |
    while read -r package version arch; do
      if [[ "${arch}" == "${rpm_arch}" || "${arch}" == noarch ]]; then
        echo "${package} ${version}"
      fi
    done | sort -u | sort -k1,1 -k2,2Vr >"${work}/versions"
  no_versions RPM
  for image in ${rpm_images}; do
    echo "::group::${id}: rpm in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.repo:/etc/yum.repos.d/${id}.repo:ro" \
      -v "${work}/${id}.repo:/etc/zypp/repos.d/${id}.repo:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-rpm.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" -e IMAGE="${image}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi

apk_arch="${rpm_arch}"
if [[ -n "${apk_images}" && -d "${site}/apk/${id}" ]]; then
  # The indexes of the repository, or with NAME of each repository in it (apk/<id>/<name>/).
  apk_dirs=("${site}/apk/${id}")
  if [[ ! -f "${site}/apk/${id}/packages.txt" ]]; then
    apk_dirs=("${site}/apk/${id}"/*/)
  fi
  : >"${work}/versions"
  for dir in "${apk_dirs[@]}"; do
    dir="${dir%/}"
    [[ -s "${dir}/${apk_arch}/Packages.adb" ]] || continue
    # "<package> <version>" lines of this architecture's index.
    awk 'NR == FNR { ids[$1] = 1; next } $1 in ids { print $2, $3 }' \
      "${dir}/${apk_arch}/packages.txt" "${dir}/packages.txt" >>"${work}/versions"
  done
  # Newest first.
  sort -u "${work}/versions" | sort -k1,1 -k2,2Vr >"${work}/versions.sorted"
  mv "${work}/versions.sorted" "${work}/versions"
  no_versions apk
  localize "${site}/apk/${id}.list" >"${work}/${id}.list"
  for image in ${apk_images}; do
    echo "::group::${id}: apk in ${image}"
    docker run --rm --network host "${docker_args[@]}" \
      -v "${work}/${id}.list:/etc/apk/repositories.d/${id}.list:ro" \
      -v "${site}/apk/${APK_KEY_NAME:?APK_KEY_NAME is required}:/etc/apk/keys/${APK_KEY_NAME}:ro" \
      -v "${work}/versions:/versions:ro" \
      -v "${script_dir}/smoke-test-apk.sh:/smoke-test.sh:ro" \
      -e COMMAND="${command}" -e IMAGE="${image}" \
      "${image}" sh /smoke-test.sh
    echo "::endgroup::"
  done
fi
