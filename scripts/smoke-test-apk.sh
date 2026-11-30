#!/bin/sh
# Runs in an Alpine container (apk-tools 3) for scripts/smoke-test.sh. /versions lists
# "<package> <version>" lines, newest first. For each package it installs the newest
# version the container can install, then the oldest one.
set -eu
apk update
for package in $(cut -d' ' -f1 /versions | uniq); do
  versions="$(awk -v p="${package}" '$1 == p { print $2 }' /versions)"
  installed=
  for version in ${versions}; do
    if apk add "${package}=${version}"; then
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
    apk add "${package}=${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  apk del "${package}" >/dev/null
done
