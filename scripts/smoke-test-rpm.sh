#!/bin/sh
# Runs in a Fedora, Enterprise Linux or openSUSE container for scripts/smoke-test.sh, with
# dnf or zypper. /versions lists "<package> <version>-<release>" lines, newest first. For
# each package it installs the newest version whose dependencies the container resolves
# (the newest release may need newer libraries than the image has), with a warning when
# that is not the newest, then the oldest one. Only the dependency check may skip a
# version: a failing download or install fails the test.
set -eu
image="${IMAGE:-the container}"
if command -v zypper >/dev/null; then
  # zypper ignores xml:base: it gets a 404 for the package on Pages and takes the next
  # baseurl, github.com.
  zypper='zypper --non-interactive --gpg-auto-import-keys'
  ${zypper} refresh
  # --dry-run resolves the dependencies and downloads nothing.
  resolves() { ${zypper} install --dry-run --oldpackage "$1" >/dev/null 2>&1; }
  install() { ${zypper} install --oldpackage "$1"; }
  downgrade() { ${zypper} install --oldpackage "$1"; }
else
  dnf -y makecache
  # dnf exits with 1 after --assumeno even when the transaction resolves; only then does
  # it print the transaction summary.
  resolves() { LC_ALL=C dnf install --assumeno "$1" 2>&1 | grep -q '^Transaction Summary'; }
  install() { dnf -y install "$1"; }
  downgrade() { dnf -y downgrade "$1" || dnf -y install --allowerasing "$1"; }
fi
# Without the package's scriptlets: they often call systemctl, and a container has no
# systemd.
remove() { rpm -e --noscripts --nodeps "$1"; }
# A version an earlier package pulled in as a dependency is installed already: dnf and
# zypper then have nothing to resolve, and the check above would skip it.
installable() { rpm -q "$1" >/dev/null 2>&1 || resolves "$1"; }
for package in $(cut -d' ' -f1 /versions | uniq); do
  # No awk: the Tumbleweed image has none.
  versions="$(while read -r p v; do if [ "${p}" = "${package}" ]; then echo "${v}"; fi; done </versions)"
  newest="$(printf '%s\n' "${versions}" | head -n1)"
  installed=
  for version in ${versions}; do
    installable "${package}-${version}" || continue
    echo "installing ${package} ${version}"
    install "${package}-${version}"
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
    downgrade "${package}-${oldest}"
    if [ -n "${COMMAND}" ]; then PACKAGE="${package}" sh -c "${COMMAND}"; fi
  fi
  remove "${package}" >/dev/null
done
