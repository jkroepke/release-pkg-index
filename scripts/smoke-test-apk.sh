#!/bin/sh
# Runs in an Alpine container (apk-tools 3) for scripts/smoke-test.sh. /versions lists
# "<package> <version>" lines, newest first. For each package it installs the newest
# version whose dependencies the container resolves, with a warning when that is not the
# newest, then the oldest one. Only the dependency check may skip a version: a failing
# download or install fails the test.
set -eu
image="${IMAGE:-the container}"
apk update
for package in $(cut -d' ' -f1 /versions | uniq); do
  versions="$(awk -v p="${package}" '$1 == p { print $2 }' /versions)"
  newest="$(printf '%s\n' "${versions}" | head -n1)"
  installed=
  for version in ${versions}; do
    # --simulate resolves the dependencies and downloads nothing.
    apk add --simulate "${package}=${version}" >/dev/null 2>&1 || continue
    echo "installing ${package} ${version}"
    apk add "${package}=${version}"
    installed="${version}"
    break
  done
  if [ -z "${installed}" ]; then
    echo "::error::no version of ${package} is installable in ${image}"
    exit 1
  fi
  if [ "${installed}" != "${newest}" ]; then
    echo "::warning::the dependencies of ${package} ${newest} do not resolve in ${image}; tested ${installed} instead"
  fi
  if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  oldest="$(printf '%s\n' "${versions}" | tail -n1)"
  if [ "${oldest}" != "${installed}" ]; then
    echo "installing ${package} ${oldest}"
    apk add "${package}=${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  apk del "${package}" >/dev/null
done
