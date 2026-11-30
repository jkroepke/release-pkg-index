#!/usr/bin/env bash
# Publishes what scripts/build.sh wrote: in the APT mode release-assets the APT index of
# every rebuilt repository as the assets of the release <prefix><id> of this repository,
# then the site as one commit on the Pages branch.
#
#   scripts/publish.sh <site> <apt-out>
#
# The release assets go first: if their upload fails, the state on the Pages branch stays
# old and the next run builds the index again. Packages first and InRelease last, so apt
# sees new hashes only once the files they belong to are there.
#
# Environment: the variables of scripts/build.sh, and
#   CHANGED   the ids scripts/build.sh rebuilt, separated by whitespace
#   GH_TOKEN  token with contents: write on GITHUB_REPOSITORY
#   GITHUB_SHA, GITHUB_SERVER_URL  set by GitHub Actions
set -euo pipefail

usage="usage: scripts/publish.sh <site> <apt-out>"
site="$(realpath "${1:?${usage}}")"
apt_out="$(realpath -m "${2:?${usage}}")"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
apt_mode="${APT_MODE:-mirror}"
apt_release_prefix="${APT_RELEASE_PREFIX:-apt-}"
branch="${PAGES_BRANCH:-gh-pages}"
server="${GITHUB_SERVER_URL:-https://github.com}"
: "${GH_TOKEN:?GH_TOKEN is required}"
export GH_REPO="${repository}"

if [[ "${apt_mode}" == release-assets ]]; then
  for id in ${CHANGED:-}; do
    dir="${apt_out}/${id}"
    [[ -s "${dir}/Packages" ]] || continue
    tag="${apt_release_prefix}${id}"
    if ! gh release view "${tag}" >/dev/null 2>&1; then
      gh release create "${tag}" --target "${GITHUB_SHA:?}" --latest=false \
        --title "APT repository for ${id}" \
        --notes "Index of the ${id} APT repository, rebuilt by release-pkg-index. The packages are the assets of the ${id} releases."
    fi
    gh release upload "${tag}" "${dir}/Packages" "${dir}/Packages.xz" --clobber
    gh release upload "${tag}" "${dir}/Release" "${dir}/Release.gpg" "${dir}/InRelease" --clobber
  done
fi

cd "${site}"
git add --all
if git diff --cached --quiet; then
  echo "${branch} is up to date"
  exit 0
fi
git -c user.name="github-actions[bot]" \
  -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
  commit --quiet -m "Update package indexes from ${repository}@${GITHUB_SHA:-local}"
# The token only reaches git through the environment, not the command line or .git/config.
git -c "credential.helper=" \
  -c "credential.helper=!f() { echo username=x-access-token; echo \"password=\${GH_TOKEN}\"; }; f" \
  push "${server}/${repository}.git" "HEAD:${branch}"
