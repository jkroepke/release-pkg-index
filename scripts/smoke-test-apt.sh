#!/bin/sh
# Runs in a Debian or Ubuntu container for scripts/smoke-test.sh. /versions lists
# "<package> <version>" lines, newest first. For each package it installs the newest
# version the container can install (the newest release may need newer libraries than the
# image has), then the oldest one.
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update
# The packages come from github.com over HTTPS; slim images have no CA bundle.
[ -s /etc/ssl/certs/ca-certificates.crt ] ||
  apt-get install -y --no-install-recommends ca-certificates
for package in $(cut -d' ' -f1 /versions | uniq); do
  versions="$(awk -v p="${package}" '$1 == p { print $2 }' /versions)"
  installed=
  for version in ${versions}; do
    apt-get install -s --no-install-recommends "${package}=${version}" >/dev/null 2>&1 || continue
    echo "installing ${package} ${version}"
    apt-get install -y --no-install-recommends "${package}=${version}"
    installed="${version}"
    break
  done
  if [ -z "${installed}" ]; then
    echo "no version of ${package} is installable"
    exit 1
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
