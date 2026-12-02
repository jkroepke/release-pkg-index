#!/usr/bin/env bash
# Runs scripts/build.sh again and again on one site, without FORCE, as the action does on
# every run after the first one, and checks what each run downloads, reuses and removes:
#
#   test/incremental.sh
#
# 1. openvpn-auth-oauth2 v1.28.0 (.deb, .rpm) and goreleaser v2.18.3 (.apk): all new.
# 2. The same again: both repositories unchanged, nothing downloaded.
# 3. A new release of each: only those are downloaded; the cached APT and RPM metadata
#    and the previous apk index give the rest.
# 4. goreleaser leaves the repositories, an older openvpn-auth-oauth2 release joins.
# 5. That release is gone again: nothing downloaded, the fourth build of the APT and RPM
#    indexes, so by-hash and the RPM snapshots keep only the last three.
# 6. rpm leaves the formats: the RPM repository leaves the site.
#
# It needs what the action installs, docker for apk mkndx, and the GitHub API.
# Environment: GITHUB_TOKEN (optional), GITHUB_API_URL, GITHUB_SERVER_URL.
set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
# build.sh would add its changed= lines to the output of the calling step.
unset GITHUB_OUTPUT

export GNUPGHOME="${work}/gnupg"
keys="$(PUBLISH=false GITHUB_ENV='' scripts/setup-gpg.sh "${work}/gpg.asc")"
GPG_FINGERPRINT="$(sed -n 's/^fingerprint=//p' <<<"${keys}")"
APK_KEY="$(sed -n 's/^apk-key=//p' <<<"${keys}")"
export GPG_FINGERPRINT APK_KEY
export PUBLIC_KEY="${work}/gpg.asc"
export GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-jkroepke/release-pkg-index}"
export APK_KEY_NAME=test.rsa.pub
# The image the action uses, so Renovate updates one place.
APK_IMAGE="$(awk '/^  apk-image:/ { found = 1 } found && /default:/ { print $2; exit }' action.yml)"
export APK_IMAGE
# Of goreleaser only the x86_64 .apk, to keep the downloads small.
export EXCLUDE_ASSETS='_amd64v[0-9]+\.|^goreleaser(?!_.*_x86_64\.apk$)'
site="${work}/site"
mkdir "${site}"
apt="${site}/apt/openvpn-auth-oauth2"
rpm="${site}/rpm/openvpn-auth-oauth2"

failed=0
fail() {
  echo "::error::run ${run}: $*"
  failed=1
}

# build <repositories> <tags, as alternatives of a regular expression> [formats]
run=0
build() {
  run=$((run + 1))
  echo "::group::run ${run}: $1, tags $2, formats ${3:-apt rpm apk}"
  REPOSITORIES="$1" TAG_PATTERN="^v($2)\$" FORMATS="${3:-apt rpm apk}" \
    scripts/build.sh "${site}" 2>&1 | tee "${work}/log"
  echo "::endgroup::"
}

# expect <count> <line>: the log of the last run has <count> lines with <line>.
expect() {
  local n
  n="$(grep -cF -- "$2" "${work}/log" || true)"
  [[ "${n}" -eq "$1" ]] || fail "expected $1 log lines with '$2', got ${n}"
}

# The files of the last three builds, and no other, in a directory of keep_generations;
# the files of the last build that it doesn't list are left out.
expect_generations() {
  local dir="$1" kept present
  shift
  [[ "$(wc -l <"${dir}/generations")" -eq 3 ]] || fail "${dir}/generations has not 3 builds"
  kept="$(tr ' ' '\n' <"${dir}/generations" | sort -u)"
  present="$(find "${dir}" -mindepth 1 -maxdepth 1 -printf '%P\n' | grep -vxF -e generations "${@/#/-e}" | sort)"
  [[ "${present}" == "${kept}" ]] || fail "${dir} holds other files than the last three builds"
}

build "jkroepke/openvpn-auth-oauth2 goreleaser/goreleaser" "1\.28\.0|2\.18\.3"
expect 1 "openvpn-auth-oauth2 v1.28.0: indexing the .deb assets"
expect 1 "openvpn-auth-oauth2 v1.28.0: indexing the .rpm assets"
expect 1 "goreleaser: downloading "
expect 1 "goreleaser: apk index for x86_64 with 1 packages, 0 from the previous index"
first_hash="$(sha512sum "${apt}/Packages" | cut -d' ' -f1)"
first_snapshot="$(head -n 1 "${rpm}/mirrorlist")"

build "jkroepke/openvpn-auth-oauth2 goreleaser/goreleaser" "1\.28\.0|2\.18\.3"
expect 1 "openvpn-auth-oauth2: unchanged"
expect 1 "goreleaser: unchanged"
expect 0 "indexing the"
expect 0 "downloading"

build "jkroepke/openvpn-auth-oauth2 goreleaser/goreleaser" "1\.28\.0|2\.3\.4|2\.18\.3|2\.20\.3"
expect 0 "v1.28.0: indexing"
expect 1 "openvpn-auth-oauth2 v2.3.4: indexing the .deb assets"
expect 1 "openvpn-auth-oauth2 v2.3.4: indexing the .rpm assets"
expect 1 "goreleaser: downloading "
expect 1 "goreleaser: apk index for x86_64 with 2 packages, 1 from the previous index"
[[ "$(grep -c '^Package:' "${apt}/Packages")" -gt "$(grep -c '^Package:' "${apt}/releases/v2.3.4.Packages")" ]] ||
  fail "Packages lacks the cached v1.28.0 stanzas"

build "jkroepke/openvpn-auth-oauth2" "1\.27\.4|1\.28\.0|2\.3\.4"
expect 1 "goreleaser: no longer in the repositories"
expect 1 "openvpn-auth-oauth2 v1.27.4: indexing the .deb assets"
expect 0 "v1.28.0: indexing"
expect 0 "v2.3.4: indexing"
for file in apk/goreleaser apk/goreleaser.list state/goreleaser.txt; do
  [[ ! -e "${site}/${file}" ]] || fail "${file} is still on the site"
done

build "jkroepke/openvpn-auth-oauth2" "1\.28\.0|2\.3\.4"
expect 0 "indexing the"
[[ ! -e "${apt}/releases/v1.27.4.Packages" && ! -e "${rpm}/releases/v1.27.4" ]] ||
  fail "the cache of the release that left is still there"
if grep -q '^Version: 1\.27\.4' "${apt}/Packages"; then
  fail "Packages still lists v1.27.4"
fi
expect_generations "${apt}/by-hash/SHA512"
expect_generations "${rpm}/repodata" repomd.xml.asc repomd.xml.key
expect_generations "${rpm}/snapshots"
[[ ! -e "${apt}/by-hash/SHA512/${first_hash}" ]] || fail "by-hash keeps the first build"
[[ ! -e "${rpm}/snapshots/${first_snapshot##*/snapshots/}" ]] || fail "the first RPM snapshot is still there"

build "jkroepke/openvpn-auth-oauth2" "1\.28\.0|2\.3\.4" apt
expect 0 "indexing the"
[[ ! -e "${rpm}" && ! -e "${site}/rpm/openvpn-auth-oauth2.repo" ]] || fail "the RPM repository is still on the site"
gpg --batch --verify "${apt}/InRelease" 2>/dev/null || fail "InRelease does not verify"

if ((failed)); then
  exit 1
fi
echo "all ${run} runs as expected"
