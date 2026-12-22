#!/usr/bin/env bash
# Builds the apk v3 indexes of one repository, called by scripts/build.sh.
#
#   scripts/apk-index.sh <site> <id> <owner/repo> <assets file>
#
# <assets file> holds the repository's .apk assets as "<tag> <name> <download url>
# <asset id> <size>" lines. For every architecture <arch> it writes, on the site:
#   apk/<id>/<arch>/Packages.adb   the index, signed with APK_KEY
#   apk/<id>/<arch>/packages.txt   the packages in the index (cache)
#   apk/<id>/<arch>/pkgname-spec   the download URL template of the index (cache)
#   apk/<id>/packages.txt          name, version and arch of every asset (cache)
#   apk/<id>/packages.format       how packages.txt was read
#   apk/<id>.list                  the line for /etc/apk/repositories.d/
#
# An apk v3 index has one pkgname-spec: a URL template with ${name} and ${version} that
# apk turns into a package's download URL. This script derives it from the assets, so
# a release's tag and the package file names must follow from the package name and
# version, for example tag v${version} and file ${name}_${version}_x86_64.apk. Packages
# that don't fit the template of most of their architecture's packages stay out, with a
# warning, and so do noarch packages.
#
# apk mkndx comes from apk-tools 3 and runs in an Alpine container. Packages that are
# already in the previous index are not downloaded again: mkndx takes them from the
# previous index when it gets a placeholder file of the same path and size.
#
# Environment:
#   APK_KEY            RSA private key (PEM) that signs the indexes (required)
#   APK_KEY_NAME       file name of the public key on the site, apk/<name>
#   APK_IMAGE          container image with apk-tools 3
#   PAGES_URL          URL of the Pages site (required)
#   GITHUB_SERVER_URL  default https://github.com
#   ALLOWED_NAMES      the package names the repository may contribute, separated by
#                      spaces, * for any characters; empty: any
#   REFRESH            true builds the indexes without reusing the previous ones or
#                      packages.txt, and downloads every package
set -euo pipefail
shopt -s nullglob inherit_errexit

usage="usage: scripts/apk-index.sh <site> <id> <owner/repo> <assets file>"
site="$(realpath "${1:?${usage}}")"
id="${2:?${usage}}"
repo="${3:?${usage}}"
assets_file="$(realpath "${4:?${usage}}")"
key="$(realpath "${APK_KEY:?APK_KEY is required}")"
key_name="${APK_KEY_NAME:?APK_KEY_NAME is required}"
image="${APK_IMAGE:?APK_IMAGE is required}"
pages_url="${PAGES_URL:?PAGES_URL is required}"
server="${GITHUB_SERVER_URL:-https://github.com}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

curl_args=(--fail --silent --show-error --location --retry 5 --retry-all-errors)
dir="${site}/apk/${id}"
mkdir -p "${dir}" "${work}/dl" "${work}/ndx"
# REFRESH drops the cache, so every package is read from its download again.
if [[ "${REFRESH:-false}" == true ]]; then
  : >"${dir}/packages.txt"
fi
# Names that a run before this format read could be ones that a package's description
# made up: with ALLOWED_NAMES they are read again.
packages_format=2
if [[ ! -s "${dir}/packages.txt" ]] ||
  [[ -n "${ALLOWED_NAMES:-}" && "$(cat "${dir}/packages.format" 2>/dev/null)" != "${packages_format}" ]]; then
  : >"${dir}/packages.txt"
  echo "${packages_format}" >"${dir}/packages.format"
fi

# Metadata of new assets. packages.txt has "<asset id> <name> <version> <arch>" lines.
: >"${work}/packages.txt"
: >"${work}/new.txt"
while read -r _ file url asset_id size; do
  if grep -q "^${asset_id} " "${dir}/packages.txt"; then
    grep "^${asset_id} " "${dir}/packages.txt" >>"${work}/packages.txt"
  else
    mkdir -p "${work}/dl/${asset_id}"
    echo "${id}: downloading ${file}"
    if ! curl "${curl_args[@]}" -o "${work}/dl/${asset_id}/${file}" "${url}"; then
      echo "::error::can't download ${url}"
      exit 1
    fi
    echo "${asset_id} dl/${asset_id}/${file}" >>"${work}/new.txt"
  fi
done <"${assets_file}"
if [[ -s "${work}/new.txt" ]]; then
  docker run --rm --network none -v "${work}:/work" -w /work "${image}" sh -euc '
    while read -r asset_id file; do
      apk mkndx --quiet --allow-untrusted -o /tmp/one.adb "${file}"
      # Only at the indentation of the package fields: the lines of a description, which
      # can look like a field, are indented deeper. One word per value for the file.
      apk adbdump /tmp/one.adb | awk -v id="${asset_id}" "
        function value(start) {
          start = substr(\$0, start)
          gsub(/[^A-Za-z0-9+._~:-]/, \"?\", start)
          return start
        }
        /^  - name: / { name = value(11) }
        /^    version: / { version = value(14) }
        /^    arch: / { print id, name, version, value(11) }"
    done <new.txt' >>"${work}/packages.txt"
fi
cp "${work}/packages.txt" "${dir}/packages.txt"

# The plan per architecture: "<arch> <spec>" and "<arch> <asset id> <path> <size>" lines.
python3 -I "${script_dir}/apk-plan.py" "${assets_file}" "${work}/packages.txt" "${server}" "${repo}" \
  >"${work}/plan.txt"

archs="$(awk '$1 == "spec" { print $2 }' "${work}/plan.txt")"
if [[ -z "${archs}" ]]; then
  # No index, so no repository line either, and no install instructions that point to one.
  echo "::warning::${id}: none of the .apk assets fits a download URL template, no apk index"
  rm -rf "${dir}" "${site}/apk/${id}.list"
  exit 0
fi
for arch_dir in "${dir}"/*/; do
  arch="$(basename "${arch_dir}")"
  grep -qxF "${arch}" <<<"${archs}" || rm -rf "${arch_dir}"
done

for arch in ${archs}; do
  # apk-plan.py leaves out other architectures; they would be paths on the site.
  if [[ ! "${arch}" =~ ^[A-Za-z0-9_]+$ ]]; then
    echo "::error::${id}: architecture ${arch} is not a plain name"
    exit 1
  fi
  spec="$(awk -v a="${arch}" '$1 == "spec" && $2 == a { print $3 }' "${work}/plan.txt")"
  out="${dir}/${arch}"
  mkdir -p "${out}"
  # The previous index only helps if its template is the same.
  reuse=false
  if [[ "${REFRESH:-false}" != true && -s "${out}/Packages.adb" && -f "${out}/pkgname-spec" ]] &&
    [[ "$(cat "${out}/pkgname-spec")" == "${spec}" ]]; then
    reuse=true
    cp "${out}/Packages.adb" "${work}/ndx/previous.adb"
    # mkndx reuses an entry for a file not newer than the index: the placeholders below,
    # never a download of this run.
    touch -d @1 "${work}/ndx/previous.adb"
  fi
  args=()
  reused=0
  while read -r _ asset_id path size; do
    mkdir -p "${work}/ndx/$(dirname "${path}")"
    if [[ "${reuse}" == true ]] && grep -qx "${asset_id}" "${out}/packages.txt"; then
      # Same path and size, older than the previous index: mkndx copies its entry.
      truncate -s "${size}" "${work}/ndx/${path}"
      touch -d @0 "${work}/ndx/${path}"
      reused=$((reused + 1))
    else
      downloaded=("${work}/dl/${asset_id}"/*)
      if ((${#downloaded[@]})); then
        mv "${downloaded[0]}" "${work}/ndx/${path}"
      else
        url="$(awk -v id="${asset_id}" '$4 == id { print $3 }' "${assets_file}")"
        echo "${id}: downloading ${url##*/}"
        if ! curl "${curl_args[@]}" -o "${work}/ndx/${path}" "${url}"; then
          echo "::error::can't download ${url}"
          exit 1
        fi
      fi
    fi
    args+=("${path}")
  done < <(awk -v a="${arch}" '$1 == "pkg" && $2 == a { print $2, $3, $4, $5 }' "${work}/plan.txt")

  previous=()
  if [[ "${reuse}" == true ]]; then
    previous=(--index previous.adb)
  fi
  echo "${id}: apk index for ${arch} with ${#args[@]} packages, ${reused} from the previous index"
  docker run --rm --network none -v "${work}/ndx:/work" -v "${key}:/key.rsa:ro" -w /work \
    "${image}" apk mkndx --allow-untrusted --sign-key /key.rsa "${previous[@]}" \
    --pkgname-spec "${spec}" --description "${id} from ${repo}" -o new.adb "${args[@]}"
  mv "${work}/ndx/new.adb" "${out}/Packages.adb"
  printf '%s\n' "${spec}" >"${out}/pkgname-spec"
  awk -v a="${arch}" '$1 == "pkg" && $2 == a { print $3 }' "${work}/plan.txt" >"${out}/packages.txt"
  # Only the placeholders and packages of this architecture.
  find "${work}/ndx" -mindepth 1 -delete
done

# apk expands ${APK_ARCH} in repository lines.
# shellcheck disable=SC2016
printf '%s/apk/%s/${APK_ARCH}/Packages.adb\n' "${pages_url}" "${id}" >"${site}/apk/${id}.list"
openssl rsa -in "${key}" -pubout -out "${site}/apk/${key_name}" 2>/dev/null
