#!/usr/bin/env bash
# Publishes what scripts/build.sh wrote: the site as one commit on the Pages branch.
#
#   scripts/publish.sh <site>
#
# Environment:
#   GITHUB_REPOSITORY  the repository that publishes the indices, owner/name (required)
#   PAGES_BRANCH       the Pages branch (default gh-pages)
#   GH_TOKEN           token with contents: write on GITHUB_REPOSITORY
#   GITHUB_SHA, GITHUB_SERVER_URL  set by GitHub Actions
set -euo pipefail
shopt -s inherit_errexit

usage="usage: scripts/publish.sh <site>"
site="$(realpath "${1:?${usage}}")"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
branch="${PAGES_BRANCH:-gh-pages}"
server="${GITHUB_SERVER_URL:-https://github.com}"
: "${GH_TOKEN:?GH_TOKEN is required}"

cd "${site}"
git add --all
if git diff --cached --quiet; then
  echo "${branch} is up to date"
  exit 0
fi
git -c user.name="github-actions[bot]" \
  -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
  commit --quiet -m "Update package indices from ${repository}@${GITHUB_SHA:-local}"
# The token only reaches git through the environment, not the command line or .git/config.
git -c "credential.helper=" \
  -c "credential.helper=!f() { echo username=x-access-token; echo \"password=\${GH_TOKEN}\"; }; f" \
  push "${server}/${repository}.git" "HEAD:${branch}"
