#!/bin/sh
# Runs in a Debian or Ubuntu container for scripts/smoke-test.sh. /versions lists
# "<package> <version>" lines, newest first. For each package it installs the newest
# version whose dependencies the container resolves (the newest release may need newer
# libraries than the image has), with a warning when that is not the newest, then the
# oldest one. Only the dependency check may skip a version: a failing download or install
# fails the test.
set -eu
image="${IMAGE:-the container}"
export DEBIAN_FRONTEND=noninteractive
apt-get update
# The packages come from github.com over HTTPS; slim images have no CA bundle.
[ -s /etc/ssl/certs/ca-certificates.crt ] ||
  apt-get install -y --no-install-recommends ca-certificates
for package in $(cut -d' ' -f1 /versions | uniq); do
  versions="$(awk -v p="${package}" '$1 == p { print $2 }' /versions)"
  newest="$(printf '%s\n' "${versions}" | head -n1)"
  installed=
  for version in ${versions}; do
    apt-get install -s --no-install-recommends "${package}=${version}" >/dev/null 2>&1 || continue
    echo "installing ${package} ${version}"
    apt-get install -y --no-install-recommends "${package}=${version}"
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
    apt-get install -y --no-install-recommends --allow-downgrades "${package}=${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  apt-get purge -y "${package}" >/dev/null
done
