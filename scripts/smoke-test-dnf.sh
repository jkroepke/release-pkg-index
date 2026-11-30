#!/bin/sh
# Runs in a Fedora or Enterprise Linux container for scripts/smoke-test.sh. /versions lists
# "<package> <version>-<release>" lines, newest first. For each package it installs the
# newest version the container can install, then the oldest one.
set -eu
dnf -y makecache
for package in $(cut -d' ' -f1 /versions | uniq); do
  versions="$(awk -v p="${package}" '$1 == p { print $2 }' /versions)"
  installed=
  for version in ${versions}; do
    if dnf -y install "${package}-${version}"; then
      installed="${version}"
      break
    fi
  done
  if [ -z "${installed}" ]; then
    echo "no version of ${package} is installable"
    exit 1
  fi
  if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  oldest="$(printf '%s\n' "${versions}" | tail -n1)"
  if [ "${oldest}" != "${installed}" ]; then
    echo "installing ${package} ${oldest}"
    dnf -y downgrade "${package}-${oldest}" || dnf -y install --allowerasing "${package}-${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  dnf -y remove "${package}" >/dev/null
done
