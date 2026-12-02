#!/usr/bin/env bash
# Prepares the signing key in its own GNUPGHOME, so the runner's keyring stays untouched,
# and writes the public key file that scripts/build.sh publishes as gpg.asc.
#
#   scripts/setup-gpg.sh <public key out>
#
# With PUBLISH=true it imports GPG_PRIVATE_KEY. The published key is PUBLIC_KEY_FILE if set,
# else the export of GPG_FINGERPRINT.
# Otherwise (pull requests) it signs with a key that exists only in this run. The public
# key file then holds that key and PUBLIC_KEY_FILE, if set: dnf checks the RPM signatures
# with the keys of gpgkey=, and the packages are signed with the real key.
#
# The apk indexes are signed with an RSA key instead: APK_PRIVATE_KEY when publishing,
# a throwaway key otherwise. It goes to <GNUPGHOME>/apk.rsa; without a key the path is
# empty. apk-key-given says whether APK_PRIVATE_KEY was set, so a test run can warn that
# publishing would fail.
#
# Environment: GNUPGHOME (required), PUBLISH, GPG_PRIVATE_KEY, GPG_PASSPHRASE,
# GPG_FINGERPRINT, PUBLIC_KEY_FILE, APK_PRIVATE_KEY, GITHUB_ENV.
set -euo pipefail
shopt -s inherit_errexit

out="${1:?usage: scripts/setup-gpg.sh <public key out>}"
: "${GNUPGHOME:?GNUPGHOME is required}"
mkdir -p "${GNUPGHOME}"
chmod 0700 "${GNUPGHOME}"

if [[ "${PUBLISH:-false}" == true ]]; then
  if [[ -z "${GPG_PRIVATE_KEY:-}" || -z "${GPG_FINGERPRINT:-}" ]]; then
    echo "::error::publish needs gpg-private-key and gpg-fingerprint"
    exit 1
  fi
  gpg --batch --pinentry-mode loopback --passphrase-fd 0 --import \
    /dev/fd/3 3<<<"${GPG_PRIVATE_KEY}" <<<"${GPG_PASSPHRASE:-}"
  if ! gpg --batch --list-secret-keys "${GPG_FINGERPRINT}" >/dev/null 2>&1; then
    echo "::error::gpg-private-key holds no secret key for ${GPG_FINGERPRINT}"
    exit 1
  fi
  if [[ -n "${PUBLIC_KEY_FILE:-}" ]]; then
    # Clients check the indexes with this file: without the signing key in it, they
    # would refuse every index of the site.
    primary="$(gpg --batch --with-colons --list-secret-keys "${GPG_FINGERPRINT}" |
      awk -F: '$1 == "fpr" && !seen++ { print $10 }')" # codespell:ignore fpr
    published="$(gpg --batch --with-colons --show-keys "${PUBLIC_KEY_FILE}" |
      awk -F: '$1 == "fpr" { print $10 }')" # codespell:ignore fpr
    if ! grep -qxF "${primary}" <<<"${published}"; then
      echo "::error::public-key-file ${PUBLIC_KEY_FILE} does not hold the signing key ${primary}"
      exit 1
    fi
    cp "${PUBLIC_KEY_FILE}" "${out}"
  else
    gpg --batch --armor --export "${GPG_FINGERPRINT}" >"${out}"
  fi
  fingerprint="${GPG_FINGERPRINT}"
else
  fingerprint="$(gpg --batch --status-fd 1 --passphrase '' \
    --quick-gen-key "release-pkg-index throwaway ${GITHUB_RUN_ID:-local}" rsa3072 sign 1d |
    awk '$2 == "KEY_CREATED" { print $4 }')"
  gpg --batch --armor --export "${fingerprint}" >"${out}"
  if [[ -n "${PUBLIC_KEY_FILE:-}" ]]; then
    cat "${PUBLIC_KEY_FILE}" >>"${out}"
  fi
fi

apk_key="${GNUPGHOME}/apk.rsa"
apk_key_given="$([[ -n "${APK_PRIVATE_KEY:-}" ]] && echo true || echo false)"
if [[ "${PUBLISH:-false}" == true ]]; then
  if [[ -n "${APK_PRIVATE_KEY:-}" ]]; then
    (umask 077 && printf '%s\n' "${APK_PRIVATE_KEY}" >"${apk_key}")
  else
    apk_key=""
  fi
else
  (umask 077 && openssl genrsa -out "${apk_key}" 2048 2>/dev/null)
fi

echo "fingerprint=${fingerprint}"
echo "apk-key=${apk_key}"
echo "apk-key-given=${apk_key_given}"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  {
    echo "RELEASE_PKG_INDEX_FINGERPRINT=${fingerprint}"
    echo "RELEASE_PKG_INDEX_APK_KEY=${apk_key}"
    echo "RELEASE_PKG_INDEX_APK_KEY_GIVEN=${apk_key_given}"
  } >>"${GITHUB_ENV}"
fi
