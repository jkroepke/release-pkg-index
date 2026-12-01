#!/bin/sh
# Runs in a Fedora, Enterprise Linux or openSUSE container for scripts/smoke-test.sh, with
# dnf or zypper. /versions lists "<package> <version>-<release>" lines, newest first. For
# each package it installs the newest version the container can install, then the oldest
# one.
set -eu
if command -v zypper >/dev/null; then
  # zypper ignores xml:base: it gets a 404 for the package on Pages and takes the next
  # baseurl, github.com.
  zypper='zypper --non-interactive --gpg-auto-import-keys'
  ${zypper} refresh
  install() { ${zypper} install --oldpackage "$1"; }
  downgrade() { ${zypper} install --oldpackage "$1"; }
else
  dnf -y makecache
  install() { dnf -y install "$1"; }
  downgrade() { dnf -y downgrade "$1" || dnf -y install --allowerasing "$1"; }
fi
# Without the package's scriptlets: they often call systemctl, and a container has no
# systemd.
remove() { rpm -e --noscripts --nodeps "$1"; }
for package in $(cut -d' ' -f1 /versions | uniq); do
  # No awk: the Tumbleweed image has none.
  versions="$(while read -r p v; do if [ "${p}" = "${package}" ]; then echo "${v}"; fi; done </versions)"
  installed=
  for version in ${versions}; do
    if install "${package}-${version}"; then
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
    downgrade "${package}-${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  remove "${package}" >/dev/null
done
