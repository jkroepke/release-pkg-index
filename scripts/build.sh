#!/usr/bin/env bash
# Builds APT and RPM indexes for the published releases of one or more GitHub
# repositories. Packages are never copied: every index entry points at the .deb or .rpm
# asset of the release it belongs to.
#
#   scripts/build.sh <site>
#
# <site> is the GitHub Pages site (a checkout of the Pages branch, empty on the first
# run). Every repository gets its own APT, RPM and apk repository <id>, its name without
# the owner; with NAME, all of them share one repository <id> = NAME, and the
# per-release caches of each are in sources/<name>/ instead of releases/. The site gets:
#   rpm/<id>/repodata/          the merged RPM repository; each package carries an
#                               xml:base of its release download URL
#   rpm/<id>/releases/<tag>/    the RPM metadata of one release (cache)
#   rpm/<id>/sources/<name>/<tag>/  the same with NAME, per repository
#   apt/<id>/releases/<tag>.Packages  the APT stanzas of one release (cache)
#   apt/<id>/sources/<name>/<tag>.Packages  the same with NAME, per repository
#   apt/<id>/Packages, ...      the APT index (Packages, Packages.xz, Release, InRelease,
#                               Release.gpg)
#   apt/<id>/by-hash/SHA512/    Packages and Packages.xz by hash, of the last builds
#   apt/<id>/mirrors.txt        the mirror list for apt's mirror+ method
#   apt/<id>.sources, rpm/<id>.repo, gpg.asc
#   apk/<id>/<arch>/Packages.adb, apk/<id>.list, apk/<key name>  see scripts/apk-index.sh;
#                               with NAME apk/<id>/<name>/<arch>/Packages.adb per
#                               repository, and apk/<id>.list has a line for each: an apk
#                               v3 index has one download URL template per architecture
#   state/<id>.txt              the settings and release assets the indexes were built
#                               from
# A run skips an <id> whose release assets and settings did not change. It only
# downloads the packages of releases it has no metadata for yet: each release's cache
# carries a key of its asset IDs and the settings that shape it, so a re-uploaded asset
# (new ID), an asset added later or a changed filter rebuilds that release. A repository
# that left REPOSITORIES, or a format a repository no longer has, leaves the site, and so
# does a repository without matching releases, with a warning (unless no repository has
# any, which fails).
#
# Every APT index is a flat repository whose Filename points at the GitHub server:
# [<owner>/]<repo>/releases/download/<tag>/<file>.deb, see apt_base. apt can't take a
# Filename from another host than the index, and GitHub Pages can't redirect, so the
# .sources file uses apt's mirror+ method: mirrors.txt lists Pages for the index files
# (type:index) and the GitHub server for the packages (type:deb).
#
# Environment:
#   REPOSITORIES        owner/repo entries, separated by whitespace (required). An entry
#                       may restrict the package names the repository contributes:
#                       owner/repo:name,name or owner/repo: name name, see allowed_names
#   NAME                one repository of this name for the packages of all of them
#                       (optional; default one repository per entry, named after it)
#   GITHUB_REPOSITORY   the repository that publishes the indexes, owner/name (required)
#   PAGES_URL           URL of the Pages site (default https://<owner>.github.io/<name>,
#                       https://<owner>.github.io for <owner>.github.io)
#   TAG_PATTERN         jq regex the release tags must match
#                       (default ^v[0-9]+\.[0-9]+\.[0-9]+$)
#   MIN_VERSION         oldest release tag to index, compared with sort -V (optional)
#   EXCLUDE_ASSETS      jq regex; assets whose name matches stay out (optional)
#   FORMATS             the indices to build, of apt, rpm and apk (default all three); a
#                       format left out leaves the site
#   SKIP_UNSIGNED_RPMS  true (default) leaves unsigned RPMs out, gpgcheck=1 refuses them
#   VERIFY_PACKAGES     true leaves out every .deb and .rpm whose signature no key of
#                       PACKAGE_KEYS made, see scripts/verify-package.py
#   PACKAGE_KEYS        armored public key file with the keys that sign the packages
#                       (required with VERIFY_PACKAGES=true)
#   RPM_PRIORITY        priority= line of the .repo files (optional)
#   PUBLIC_KEY          armored public key file to publish as gpg.asc (required)
#   GPG_FINGERPRINT     key that signs InRelease, Release.gpg and repomd.xml.asc; unset
#                       builds unsigned indexes
#   GPG_PASSPHRASE      passphrase of that key
#   GITHUB_TOKEN        optional, for the GitHub API rate limit
#   GITHUB_API_URL      default https://api.github.com
#   GITHUB_SERVER_URL   default https://github.com, the host of the release downloads
#   APK_KEY, APK_KEY_NAME, APK_IMAGE  for the apk indexes, see scripts/apk-index.sh
#   FORCE               true rebuilds every repository even if its releases did not change
#   REFRESH             true also drops the per-release caches and downloads every package
set -euo pipefail
# A failure inside $(...) is fatal too, for example a failed API request in releases.
shopt -s nullglob inherit_errexit

usage="usage: scripts/build.sh <site>"
site="$(realpath "${1:?${usage}}")"
# This script never writes a symbolic link, and it would write through one: the site is
# a checkout of the Pages branch, and whoever can push there could point a link at any
# file of the runner. The action checks out the branch without links (core.symlinks);
# site-files can still bring one.
links="$(find "${site}" -name .git -prune -o -type l -print)"
if [[ -n "${links}" ]]; then
  echo "::error::symbolic links on the site, remove them from the Pages branch or from site-files: ${links//$'\n'/ }"
  exit 1
fi
# Split on whitespace without globbing: with nullglob a stray * or ? would drop an entry.
read -r -d '' -a entries <<<"${REPOSITORIES:?REPOSITORIES is required}" || true
# An entry is owner/repo, or owner/repo: followed by the package names the repository
# may contribute, separated by commas or whitespace, up to the next owner/repo: names
# have no slash. allowed_names[<owner/repo>] holds them separated by spaces; a repository
# without it contributes any package.
repositories=()
declare -A allowed_names=()
current=""
for entry in "${entries[@]}"; do
  names=""
  if [[ "${entry}" == */* ]]; then
    repo="${entry%%:*}"
    if [[ ! "${repo}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
      echo "::error::${repo} is not an owner/repo entry"
      exit 1
    fi
    repositories+=("${repo}")
    current=""
    if [[ "${entry}" == *:* ]]; then
      current="${repo}"
      allowed_names["${repo}"]=""
      names="${entry#*:}"
    fi
  elif [[ -n "${current}" ]]; then
    names="${entry}"
  else
    echo "::error::${entry} is not an owner/repo entry"
    exit 1
  fi
  # Without globbing: * is part of a name.
  IFS=$', \t' read -r -a list <<<"${names}" || true
  for name in "${list[@]}"; do
    # Package names, and * for any characters.
    if [[ ! "${name}" =~ ^[A-Za-z0-9*][A-Za-z0-9+._*-]*$ ]]; then
      echo "::error::${current}: ${name} is not a package name"
      exit 1
    fi
    allowed_names["${current}"]+="${allowed_names["${current}"]:+ }${name}"
  done
done
for repo in "${!allowed_names[@]}"; do
  if [[ -z "${allowed_names["${repo}"]}" ]]; then
    echo "::error::${repo}: no package names after the colon"
    exit 1
  fi
done
merge_name="${NAME:-}"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
owner="${repository%%/*}"
name="${repository#*/}"
# A repository <owner>.github.io is served at the root of the domain.
if [[ "${name,,}" == "${owner,,}.github.io" ]]; then
  pages_url="${PAGES_URL:-https://${owner,,}.github.io}"
else
  pages_url="${PAGES_URL:-https://${owner,,}.github.io/${name}}"
fi
pages_url="${pages_url%/}"
tag_pattern="${TAG_PATTERN:-^v[0-9]+\\.[0-9]+\\.[0-9]+$}"
min_version="${MIN_VERSION:-}"
exclude_assets="${EXCLUDE_ASSETS:-}"
read -r -d '' -a formats <<<"${FORMATS:-apt rpm apk}" || true
extensions=()
for format in "${formats[@]}"; do
  case "${format}" in
  apt) extensions+=(deb) ;;
  rpm | apk) extensions+=("${format}") ;;
  *)
    echo "::error::formats: ${format} is none of apt, rpm and apk"
    exit 1
    ;;
  esac
done
if [[ "${#extensions[@]}" -eq 0 ]]; then
  echo "::error::formats is empty"
  exit 1
fi
# The asset names of the formats, as a jq regular expression.
asset_pattern="\\.($(IFS='|' && echo "${extensions[*]}"))\$"
skip_unsigned_rpms="${SKIP_UNSIGNED_RPMS:-true}"
verify_packages="${VERIFY_PACKAGES:-false}"
rpm_priority="${RPM_PRIORITY:-}"
public_key="$(realpath "${PUBLIC_KEY:?PUBLIC_KEY is required}")"
api_url="${GITHUB_API_URL:-https://api.github.com}"
server="${GITHUB_SERVER_URL:-https://github.com}"
server="${server%/}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# The keys that may sign the packages, as the keyring gpgv takes, and their hash for the
# cache keys: a new key file checks every package again.
keys_hash=""
if [[ "${verify_packages}" == true ]]; then
  if [[ -z "${PACKAGE_KEYS:-}" ]]; then
    echo "::error::verify-package-signatures needs public-key-file, the keys that sign the packages"
    exit 1
  fi
  mkdir -m 700 "${work}/keys"
  gpg --homedir "${work}/keys" --batch --quiet --import "${PACKAGE_KEYS}"
  gpg --homedir "${work}/keys" --batch --export >"${work}/packages.gpg"
  if [[ ! -s "${work}/packages.gpg" ]]; then
    echo "::error::public-key-file ${PACKAGE_KEYS} holds no key"
    exit 1
  fi
  keys_hash="$(sha256sum "${PACKAGE_KEYS}" | cut -d' ' -f1)"
fi

curl_args=(--fail --silent --show-error --location --retry 5 --retry-all-errors)
api_args=(-H "Accept: application/vnd.github+json")
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  # From a file in the private work directory, so the token is not in curl's arguments.
  (umask 077 && printf 'Authorization: Bearer %s\n' "${GITHUB_TOKEN}" >"${work}/auth-header")
  api_args+=(-H "@${work}/auth-header")
fi

sign() {
  gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 \
    --local-user "${GPG_FINGERPRINT}" "$@" <<<"${GPG_PASSPHRASE:-}"
}

# The key, indented for the Signed-By field of a .sources file.
signed_by="$(sed 's/^$/./; s/^/    /' "${public_key}")"

# Published releases with a matching tag as "<tag> <asset name> <download url> <asset id>
# <size>" lines, for the .deb, .rpm and .apk assets, from MIN_VERSION on. Drafts and pre-releases stay
# out.
releases() {
  local repo="$1" page=1 out
  while :; do
    if ! out="$(curl "${curl_args[@]}" "${api_args[@]}" \
      "${api_url}/repos/${repo}/releases?per_page=100&page=${page}")"; then
      echo "::error::can't list the releases of ${repo} (page ${page})" >&2
      exit 1
    fi
    [[ "$(jq length <<<"${out}")" -gt 0 ]] || break
    jq -r --arg tags "${tag_pattern}" --arg exclude "${exclude_assets}" --arg assets "${asset_pattern}" '
      .[] | select(.draft == false and .prerelease == false and (.tag_name | test($tags)))
      | .tag_name as $tag | .assets[]
      | select(.state == "uploaded" and (.name | test($assets)))
      | select($exclude == "" or (.name | test($exclude) | not))
      | "\($tag) \(.name) \(.browser_download_url) \(.id) \(.size)"' <<<"${out}"
    page=$((page + 1))
  done | sort | while read -r tag rest; do
    # sort -V puts the older of two versions first.
    if [[ -z "${min_version}" ]] ||
      [[ "$(printf '%s\n%s\n' "${min_version}" "${tag}" | sort -V | head -n1)" == "${min_version}" ]]; then
      echo "${tag} ${rest}"
    fi
  done
}

# The version of what this script writes. Raising it rebuilds every site and drops the
# per-release caches on the next run, for a change to the indices that existing sites
# need.
format=1

# The cache key of one release in one format: the settings that shape its metadata and
# the IDs of its assets with that extension. A new ID means the asset was uploaded again.
cache_key() {
  local tag="$1" ext="$2" assets="$3" extra="$4"
  echo "format=${format} ${extra}"
  awk -v tag="${tag}" -v ext="${ext}" '$1 == tag && $2 ~ ("\\." ext "$") { print $2, $4 }' <<<"${assets}"
}

# The settings that decide which packages of <repo> a release's cache holds, for its
# cache key: the allowed names, and the package keys. Empty without either, so the caches
# from before these settings stay valid. Raising vet_version checks the packages again on
# the next run, for a check that got stricter.
vet_version=3
vetted() {
  [[ "${verify_packages}" == true || -n "${allowed_names["$1"]+set}" ]]
}
vet_key() {
  local repo="$1"
  vetted "${repo}" || return 0
  printf ' vet=%s' "${vet_version}"
  if [[ -n "${allowed_names["${repo}"]+set}" ]]; then
    printf ' names=%s' "${allowed_names["${repo}"]// /,}"
  fi
  if [[ "${verify_packages}" == true ]]; then
    printf ' verify=%s' "${keys_hash}"
  fi
}

# Leaves out the packages in <dir> that <repo> must not contribute: a name outside its
# allowed names, or, with VERIFY_PACKAGES, a signature that no key of PACKAGE_KEYS made.
#   vet <repo> <tag> <dir>
vet() {
  local repo="$1" tag="$2" dir="$3" file name names reason status pattern ok
  local keyring=() allowed=()
  [[ "${verify_packages}" == true ]] && keyring=("${work}/packages.gpg")
  vetted "${repo}" || return 0
  read -r -a allowed <<<"${allowed_names["${repo}"]-}" || true
  for file in "${dir}"/*; do
    status=0
    reason="$(python3 -I "${script_dir}/verify-package.py" "${file}" "${keyring[@]}" 2>&1 >"${work}/name")" ||
      status=$?
    name="$(head -n 1 "${work}/name")"
    if [[ "${status}" -gt 1 ]]; then
      echo "::error::${repo#*/} ${tag}: can't check ${file##*/}: ${reason}"
      exit 1
    fi
    if [[ -n "${name}" && -n "${allowed_names["${repo}"]+set}" ]]; then
      ok=false
      for pattern in "${allowed[@]}"; do
        # The pattern unquoted: * matches any characters.
        # shellcheck disable=SC2053
        if [[ "${name}" == ${pattern} ]]; then
          ok=true
          break
        fi
      done
      if [[ "${ok}" != true ]]; then
        names="${allowed[*]}"
        echo "::warning::${repo#*/} ${tag}: ${file##*/} is the package ${name}, which is not one of the names ${repo} may contribute (${names// /, }), leaving it out"
        rm -f "${file}"
        continue
      fi
    fi
    if [[ "${status}" -ne 0 ]]; then
      reason="${reason//$'\n'/ }"
      if [[ "${#keyring[@]}" -gt 0 ]]; then
        echo "::warning::${repo#*/} ${tag}: ${file##*/}: ${reason}, leaving it out (verify-package-signatures)"
      else
        echo "::warning::${repo#*/} ${tag}: ${file##*/}: ${reason}, leaving it out"
      fi
      rm -f "${file}"
    fi
  done
}

# Stops when the checks left out every package of <repo> in a format: an unsigned format or
# a typo in a name would otherwise publish an index without them, and take them away from
# everyone who installed the repository.
none_left() {
  local repo="$1" ext="$2"
  echo "::error::${repo}: the package checks left out every .${ext} package, see the warnings above; correct the package names or public-key-file, sign the packages, or leave the format out of formats"
  exit 1
}

# Whether the cache with the key file <file> holds <key>. Warns when it was built from
# other assets of the same release, which happens when an asset was uploaded again (or
# added later), or a setting changed.
cache_valid() {
  local file="$1" key="$2" id="$3" tag="$4" ext="$5"
  [[ -f "${file}" ]] || return 1
  [[ "$(cat "${file}")" != "${key}" ]] || return 0
  echo "::warning::${id} ${tag}: the .${ext} assets or settings changed since the last build, indexing the release again"
  return 1
}

# Downloads the assets of one release with the given extension into a directory.
download() {
  local tag="$1" ext="$2" dir="$3" assets="$4"
  mkdir -p "${dir}"
  # The file takes the asset name: the URL can carry it percent-encoded (a + as %2B), and
  # the name is what ends up in Filename and the RPM location.
  awk -v tag="${tag}" -v ext="${ext}" '$1 == tag && $2 ~ ("\\." ext "$") { print $2, $3 }' <<<"${assets}" |
    while read -r name url; do
      if ! curl "${curl_args[@]}" -o "${dir}/${name}" "${url}"; then
        echo "::error::can't download ${url}"
        exit 1
      fi
    done
}

# apt resolves a flat repository's Filename relative to the URI, and zypper takes the
# packages from the same base. The URI is <server>/<owner>/ when the repositories of
# <id> all have the owner of this repository, so the paths stay short and the .sources
# of earlier single-owner setups keep working, and <server>/ otherwise.
#   apt_base <owner/repo>...
apt_base() {
  local repo
  for repo in "$@"; do
    if [[ "${repo%%/*}" != "${owner}" ]]; then
      echo "${server}/"
      return
    fi
  done
  echo "${server}/${owner}/"
}

# The directory of the per-release caches of <repo> below <dir> (apt/<id> or rpm/<id>):
# releases/, or sources/<name>/ with NAME, as the repositories share tags.
cache_dir() {
  local dir="$1" repo="$2"
  if [[ -n "${merge_name}" ]]; then
    echo "${dir}/sources/${repo#*/}"
  else
    echo "${dir}/releases"
  fi
}

# Removes the caches below <dir> of the other layout and, with NAME, of the repositories
# without releases of the format: prune_caches <dir> <owner/repo>...
prune_caches() {
  local dir="$1" cache
  shift
  if [[ -z "${merge_name}" ]]; then
    rm -rf "${dir}/sources"
    return
  fi
  rm -rf "${dir}/releases"
  for cache in "${dir}/sources"/*/; do
    cache="${cache%/}"
    printf '%s\n' "${@#*/}" | grep -qxF "${cache##*/}" || rm -rf "${cache}"
  done
}

# The repositories of the current <id> that have releases with <ext> assets.
with_format() {
  local ext="$1" repo
  for repo in "${sources[@]}"; do
    if [[ -n "${tags_of["${repo} ${ext}"]}" ]]; then
      echo "${repo}"
    fi
  done
}

# The path of a release download of <repo> below apt_base.
release_path() {
  local repo="$1" base="$2"
  echo "${repo#"${base#"${server}/"}"}/releases/download/"
}

# GitHub Pages serves every file with a cache time of 10 minutes, so right after a publish
# a client can get the new InRelease or repomd.xml and an old file it lists. Files named
# by their hash never change, so the ones of the last <generations> builds stay:
#   keep_generations <dir> <file>...
# records the files (names relative to <dir>) as the newest build in <dir>/generations
# and deletes the files in <dir> that none of the kept builds lists.
generations=3
keep_generations() {
  local dir="$1" file
  shift
  {
    tail -n "$((generations - 1))" "${dir}/generations" 2>/dev/null || true
    echo "$*"
  } >"${work}/generations"
  mv "${work}/generations" "${dir}/generations"
  for file in "${dir}"/*; do
    [[ "${file}" != "${dir}/generations" ]] || continue
    tr ' ' '\n' <"${dir}/generations" | grep -qxF "${file#"${dir}/"}" || rm -rf "${file}"
  done
}

apt_index() {
  local id="$1" base="$2" description="$3"
  local repo tags assets tag cached key cache dir="${site}/apt/${id}" archs
  local repos=()
  mapfile -t repos < <(with_format deb)
  mkdir -p "${dir}"
  prune_caches "${dir}" "${repos[@]}"
  # The index files of the last build, and of an earlier layout, go.
  find "${dir}" -mindepth 1 -maxdepth 1 -type f -delete
  : >"${work}/Packages.all"
  for repo in "${repos[@]}"; do
    tags="${tags_of["${repo} deb"]}"
    assets="${assets_of["${repo}"]}"
    cache="$(cache_dir "${dir}" "${repo}")"
    if [[ "${REFRESH:-false}" == true ]]; then
      rm -rf "${cache}"
    fi
    mkdir -p "${cache}"
    for tag in ${tags}; do
      cached="${cache}/${tag}.Packages"
      key="$(cache_key "${tag}" deb "${assets}" "base=${base}$(vet_key "${repo}")")"
      # Empty when every package was left out.
      if [[ -f "${cached}" ]] && cache_valid "${cache}/${tag}.key" "${key}" "${repo#*/}" "${tag}" deb; then
        continue
      fi
      rm -f "${cache}/${tag}.key"
      echo "${repo#*/} ${tag}: indexing the .deb assets"
      download "${tag}" deb "${work}/deb/${tag}" "${assets}"
      vet "${repo}" "${tag}" "${work}/deb/${tag}"
      # Run in the parent directory, the stanzas get Filename: <tag>/<file>.deb.
      (cd "${work}/deb" && apt-ftparchive packages "${tag}") |
        sed "s#^Filename: #Filename: $(release_path "${repo}" "${base}")#" \
          >"${work}/Packages"
      mv "${work}/Packages" "${cached}"
      printf '%s\n' "${key}" >"${cache}/${tag}.key"
      rm -rf "${work}/deb/${tag}"
    done
    # Releases that are gone upstream leave the index.
    for cached in "${cache}"/*.Packages; do
      tag="$(basename "${cached}" .Packages)"
      grep -qxF "${tag}" <<<"${tags}" || rm -f "${cached}" "${cache}/${tag}.key"
    done
    if vetted "${repo}" && ! grep -q '^Package:' "${cache}"/*.Packages; then
      none_left "${repo}" deb
    fi
    # apt-ftparchive ends every stanza with an empty line.
    for tag in ${tags}; do
      cat "${cache}/${tag}.Packages"
    done >>"${work}/Packages.all"
  done
  mv "${work}/Packages.all" "${dir}/Packages"
  xz -9 --keep --force "${dir}/Packages"
  # apt fetches the index files by their hash (Acquire-By-Hash), the strongest one in
  # Release. That works for flat repositories too: ./by-hash/SHA512/<hash>.
  local byhash="${dir}/by-hash/SHA512" hashes=() file hash
  mkdir -p "${byhash}"
  for file in Packages Packages.xz; do
    hash="$(sha512sum "${dir}/${file}" | cut -d' ' -f1)"
    cp "${dir}/${file}" "${byhash}/${hash}"
    hashes+=("${hash}")
  done
  keep_generations "${byhash}" "${hashes[@]}"
  archs="$(awk '$1 == "Architecture:" && $2 != "all" { print $2 }' "${dir}/Packages" | sort -u | xargs)"
  (
    cd "${dir}"
    # Only the index files, not releases/ or mirrors.txt.
    apt-ftparchive \
      -o "APT::FTPArchive::Release::Origin=${owner}" \
      -o "APT::FTPArchive::Release::Label=${id}" \
      -o "APT::FTPArchive::Release::Architectures=${archs}" \
      -o "APT::FTPArchive::Release::Description=${id} from ${description}" \
      -o "APT::FTPArchive::Release::Acquire-By-Hash=yes" \
      -o "APT::FTPArchive::Release::Default-Patterns=false" \
      -o "APT::FTPArchive::Release::Patterns::=Packages" \
      -o "APT::FTPArchive::Release::Patterns::=Packages.xz" \
      release . >"${work}/Release"
    mv "${work}/Release" Release
    if [[ -n "${GPG_FINGERPRINT:-}" ]]; then
      sign --clearsign -o InRelease Release
      sign --armor --detach-sign -o Release.gpg Release
    fi
  )

  printf '%s/apt/%s/\ttype:index\n%s\ttype:deb\n' "${pages_url}" "${id}" "${base}" \
    >"${dir}/mirrors.txt"
  cat >"${site}/apt/${id}.sources" <<EOF
Types: deb
URIs: mirror+${pages_url}/apt/${id}/mirrors.txt
Suites: ./
Signed-By:
${signed_by}
EOF
}

rpm_repo() {
  local id="$1" base="$2"
  local repo tags assets cache tag meta key rpm status file left dir="${site}/rpm/${id}"
  local repos=() merge=()
  mapfile -t repos < <(with_format rpm)
  mkdir -p "${dir}"
  prune_caches "${dir}" "${repos[@]}"
  for repo in "${repos[@]}"; do
    tags="${tags_of["${repo} rpm"]}"
    assets="${assets_of["${repo}"]}"
    cache="$(cache_dir "${dir}" "${repo}")"
    if [[ "${REFRESH:-false}" == true ]]; then
      rm -rf "${cache}"
    fi
    # Caches of the layout before the cache keys.
    rm -f "${cache}/.layout"
    mkdir -p "${cache}"
    for tag in ${tags}; do
      meta="${cache}/${tag}"
      # The layout: xml:base and the relative location of each package.
      key="$(cache_key "${tag}" rpm "${assets}" "layout=${rpm_layout} base=${base} unsigned=${skip_unsigned_rpms}$(vet_key "${repo}")")"
      if [[ -s "${meta}/repodata/repomd.xml" ]] && cache_valid "${meta}/.key" "${key}" "${repo#*/}" "${tag}" rpm; then
        continue
      fi
      rm -rf "${meta}"
      echo "${repo#*/} ${tag}: indexing the .rpm assets"
      download "${tag}" rpm "${work}/rpm/${tag}" "${assets}"
      vet "${repo}" "${tag}" "${work}/rpm/${tag}"
      # verify-package-signatures already left out the unsigned ones.
      if [[ "${skip_unsigned_rpms}" == true && "${verify_packages}" != true ]]; then
        for rpm in "${work}/rpm/${tag}"/*.rpm; do
          status=0
          python3 -I "${script_dir}/rpm-signed.py" "${rpm}" || status=$?
          if [[ "${status}" -gt 1 ]]; then
            exit 1
          elif [[ "${status}" -eq 1 ]]; then
            echo "::warning::${repo#*/} ${tag}: ${rpm##*/} is not signed, leaving it out (skip-unsigned-rpms)"
            rm -f "${rpm}"
          fi
        done
      fi
      mkdir -p "${meta}"
      # dnf takes the location from xml:base (the base) and href (the rest of the URL),
      # zypper ignores xml:base: Pages has no package and answers 404, and zypper takes
      # the next baseurl of the .repo file, the base.
      createrepo_c --quiet --no-database --simple-md-filenames \
        --baseurl "${base}" \
        --location-prefix "$(release_path "${repo}" "${base}")${tag}/" \
        --outputdir "${meta}" "${work}/rpm/${tag}"
      printf '%s\n' "${key}" >"${meta}/.key"
      rm -rf "${work}/rpm/${tag}"
    done
    for meta in "${cache}"/*/; do
      tag="$(basename "${meta}")"
      grep -qxF "${tag}" <<<"${tags}" || rm -rf "${meta}"
    done
    if vetted "${repo}"; then
      left=false
      for tag in ${tags}; do
        if [[ -n "$(python3 -I "${script_dir}/rpm-packages.py" "${cache}/${tag}/repodata")" ]]; then
          left=true
          break
        fi
      done
      [[ "${left}" == true ]] || none_left "${repo}" rpm
    fi
    for tag in ${tags}; do
      merge+=(--repo "file://${cache}/${tag}/")
    done
  done
  rm -rf "${work}/merged"
  # mergerepo_c keeps each package's xml:base. --all: every version, not only the newest.
  mergerepo_c --all --no-database --omit-baseurl --outputdir "${work}/merged" "${merge[@]}" >/dev/null
  # The metadata files are named by their hash; the ones of the last builds stay next to
  # the new repomd.xml.
  mkdir -p "${dir}/repodata"
  local files=()
  for file in "${work}/merged/repodata"/*; do
    files+=("${file##*/}")
    mv "${file}" "${dir}/repodata/"
  done
  keep_generations "${dir}/repodata" "${files[@]}"
  if [[ -n "${GPG_FINGERPRINT:-}" ]]; then
    sign --armor --detach-sign -o "${dir}/repodata/repomd.xml.asc" "${dir}/repodata/repomd.xml"
  fi
  # zypper offers the key at this place when a repository is added by its URL alone,
  # without the .repo file and its gpgkey.
  cp "${public_key}" "${dir}/repodata/repomd.xml.key"
  # For a few minutes after a publish the Pages cache can serve a new repomd.xml with the
  # old repomd.xml.asc. So the .repo file names a mirror list instead of repodata/: it
  # points to a snapshot of this build's repodata that never changes, and a cached, older
  # mirror list to the snapshot of an earlier build, which stays for a few builds.
  # repodata/ stays for older .repo files and zypper addrepo with the bare URL.
  local snapshot
  snapshot="$(sha256sum "${dir}/repodata/repomd.xml" | cut -c1-16)"
  mkdir -p "${dir}/snapshots/${snapshot}/repodata"
  for file in "${files[@]}" repomd.xml.asc repomd.xml.key; do
    if [[ -f "${dir}/repodata/${file}" ]]; then
      cp "${dir}/repodata/${file}" "${dir}/snapshots/${snapshot}/repodata/"
    fi
  done
  keep_generations "${dir}/snapshots" "${snapshot}"
  # dnf takes the packages from xml:base; zypper ignores it, gets a 404 from Pages and
  # tries the next mirror, the base.
  printf '%s\n' "${pages_url}/rpm/${id}/snapshots/${snapshot}/" "${base}" >"${dir}/mirrorlist"
  {
    echo "[${owner}-${id}]"
    echo "name=${id} from ${owner}"
    echo "mirrorlist=${pages_url}/rpm/${id}/mirrorlist"
    echo "enabled=1"
    echo "gpgcheck=1"
    echo "repo_gpgcheck=1"
    # A failing repository doesn't stop dnf 4 from using the others.
    echo "skip_if_unavailable=1"
    echo "gpgkey=${pages_url}/gpg.asc"
    if [[ -n "${rpm_priority}" ]]; then
      echo "priority=${rpm_priority}"
    fi
  } >"${site}/rpm/${id}.repo"
}

# The apk indexes of <id>, see scripts/apk-index.sh. An apk v3 index has one download
# URL template per architecture, and the URLs carry the repository, so with NAME every
# repository gets its own indexes in apk/<id>/<name>/, and apk/<id>.list a line for each.
apk_repo() {
  local id="$1"
  local repo entry dir="${site}/apk/${id}"
  local repos=()
  mapfile -t repos < <(with_format apk)
  if [[ -z "${merge_name}" ]]; then
    rm -f "${dir}"/*.list
    awk '$2 ~ /\.apk$/' <<<"${assets_of["${sources[0]}"]}" >"${work}/apk-assets.txt"
    PAGES_URL="${pages_url}" GITHUB_SERVER_URL="${server}" ALLOWED_NAMES="${allowed_names["${sources[0]}"]-}" \
      "${script_dir}/apk-index.sh" "${site}" "${id}" "${sources[0]}" "${work}/apk-assets.txt"
    return
  fi
  # The indexes of the layout without NAME, and of repositories without .apk assets.
  mkdir -p "${dir}"
  for entry in "${dir}"/*; do
    printf '%s\n' "${repos[@]#*/}" | grep -qxF "${entry##*/}" || rm -rf "${entry}"
  done
  for repo in "${repos[@]}"; do
    awk '$2 ~ /\.apk$/' <<<"${assets_of["${repo}"]}" >"${work}/apk-assets.txt"
    PAGES_URL="${pages_url}" GITHUB_SERVER_URL="${server}" ALLOWED_NAMES="${allowed_names["${repo}"]-}" \
      "${script_dir}/apk-index.sh" "${site}" "${id}/${repo#*/}" "${repo}" "${work}/apk-assets.txt"
  done
  local lists=("${dir}"/*.list)
  if ((${#lists[@]} == 0)); then
    rm -rf "${dir}" "${site}/apk/${id}.list"
    return
  fi
  cat "${lists[@]}" >"${site}/apk/${id}.list"
  rm -f "${lists[@]}"
}

rpm_layout=2

# Repository names become directory names and tags; two owners with the same repository
# name would share them.
names="$(for repo in "${repositories[@]}"; do echo "${repo#*/}"; done)"
if [[ -n "$(sort <<<"${names}" | uniq -d)" ]]; then
  echo "::error::repository names must be unique: $(sort <<<"${names}" | uniq -d | xargs)"
  exit 1
fi
# The repositories on the site: one per entry, or NAME for all of them.
if [[ -n "${merge_name}" ]]; then
  if [[ ! "${merge_name}" =~ ^[A-Za-z0-9_.-]+$ || "${merge_name}" == . || "${merge_name}" == .. ]]; then
    echo "::error::name ${merge_name} is not a plain file name"
    exit 1
  fi
  ids="${merge_name}"
else
  ids="${names}"
fi

mkdir -p "${site}/state"
cp "${public_key}" "${site}/gpg.asc"

# A change of a setting that ends up in the indexes rebuilds them.
settings="# format=${format} apt=mirror pages=${pages_url}"
settings+=" formats=${formats[*]} tags=${tag_pattern} min=${min_version} exclude=${exclude_assets}"
settings+=" unsigned=${skip_unsigned_rpms} priority=${rpm_priority}"
settings+=" key=$(sha256sum "${public_key}" | cut -d' ' -f1) rpm-layout=${rpm_layout}"
# Only when set, so the state of earlier runs stays valid.
if [[ "${verify_packages}" == true ]]; then
  settings+=" verify=${keys_hash}"
fi
if [[ "${verify_packages}" == true || "${#allowed_names[@]}" -gt 0 ]]; then
  settings+=" vet=${vet_version}"
fi
if [[ "${#allowed_names[@]}" -gt 0 ]]; then
  settings+=" names=$(for repo in "${!allowed_names[@]}"; do echo "${repo}:${allowed_names["${repo}"]// /,}"; done | sort | xargs)"
fi
if [[ -n "${APK_KEY:-}" ]]; then
  settings+=" apk-key=$(sha256sum "${APK_KEY}" | cut -d' ' -f1) apk-key-name=${APK_KEY_NAME:-}"
fi

# Repositories that left REPOSITORIES leave the site.
for state in "${site}/state"/*.txt; do
  id="$(basename "${state}" .txt)"
  grep -qxF "${id}" <<<"${ids}" && continue
  echo "${id}: no longer in the repositories, removing its indices"
  rm -rf "${site}/apt/${id}" "${site}/apt/${id}.sources" "${site}/rpm/${id}" "${site}/rpm/${id}.repo" \
    "${site}/apk/${id}" "${site}/apk/${id}.list" "${state}"
done

# Removes the indices of <id> in the formats given: remove <id> <format>...
remove() {
  local id="$1" format
  shift
  for format in "$@"; do
    case "${format}" in
    apt) rm -rf "${site}/apt/${id}" "${site}/apt/${id}.sources" ;;
    rpm) rm -rf "${site}/rpm/${id}" "${site}/rpm/${id}.repo" ;;
    apk) rm -rf "${site}/apk/${id}" "${site}/apk/${id}.list" ;;
    esac
  done
}

changed=()
indexed=0
declare -A assets_of tags_of
for id in ${ids}; do
  if [[ -n "${merge_name}" ]]; then
    sources=("${repositories[@]}")
  else
    for repo in "${repositories[@]}"; do
      [[ "${repo#*/}" != "${id}" ]] || sources=("${repo}")
    done
  fi
  assets_of=()
  tags_of=()
  state="${settings}"
  deb_tags="" rpm_tags="" apk_tags=""
  for repo in "${sources[@]}"; do
    assets="$(releases "${repo}")"
    # A tag becomes a file or directory name in the caches.
    slashed="$(awk '$1 ~ /\// { print $1 }' <<<"${assets}" | sort -u | xargs)"
    if [[ -n "${slashed}" ]]; then
      echo "::error::${repo}: tags with a slash can't be indexed, narrow tag-pattern: ${slashed}"
      exit 1
    fi
    for ext in deb rpm apk; do
      tags_of["${repo} ${ext}"]="$(awk -v ext="${ext}" '$2 ~ ("\\." ext "$") { print $1 }' <<<"${assets}" | sort -uV)"
    done
    if [[ -z "${tags_of["${repo} deb"]}${tags_of["${repo} rpm"]}${tags_of["${repo} apk"]}" ]]; then
      # One repository without packages, for example a new one, doesn't hold up the others.
      echo "::warning::no releases with assets of the formats ${formats[*]} in ${repo}, leaving it out"
      continue
    fi
    assets_of["${repo}"]="${assets}"
    deb_tags+=" ${tags_of["${repo} deb"]}"
    rpm_tags+=" ${tags_of["${repo} rpm"]}"
    apk_tags+=" ${tags_of["${repo} apk"]}"
    # One repository of its own keeps the state of the layout before NAME.
    if [[ -n "${merge_name}" ]]; then
      state+=$'\n'"$(awk -v repo="${repo}" '{ print repo, $1, $2, $4 }' <<<"${assets}")"
    else
      state+=$'\n'"$(awk '{ print $1, $2, $4 }' <<<"${assets}")"
    fi
  done
  deb_tags="$(xargs <<<"${deb_tags}")"
  rpm_tags="$(xargs <<<"${rpm_tags}")"
  apk_tags="$(xargs <<<"${apk_tags}")"
  if [[ -z "${deb_tags}${rpm_tags}${apk_tags}" ]]; then
    if [[ -f "${site}/state/${id}.txt" ]]; then
      remove "${id}" apt rpm apk
      rm -f "${site}/state/${id}.txt"
    fi
    continue
  fi
  indexed=$((indexed + 1))
  if [[ "${FORCE:-false}" != true && -f "${site}/state/${id}.txt" ]] &&
    [[ "$(cat "${site}/state/${id}.txt")" == "${state}" ]]; then
    echo "${id}: unchanged"
    continue
  fi
  # A format the repositories no longer have leaves the site.
  [[ -n "${deb_tags}" ]] || remove "${id}" apt
  [[ -n "${rpm_tags}" ]] || remove "${id}" rpm
  [[ -n "${apk_tags}" ]] || remove "${id}" apk
  echo "${id}: building indices for $(wc -w <<<"${deb_tags}") releases with .deb," \
    "$(wc -w <<<"${rpm_tags}") with .rpm, $(wc -w <<<"${apk_tags}") with .apk"
  # Only the repositories with packages shape the base and the description.
  mapfile -t sources < <(printf '%s\n' "${sources[@]}" | while read -r repo; do
    [[ -z "${assets_of["${repo}"]+set}" ]] || echo "${repo}"
  done)
  base="$(apt_base "${sources[@]}")"
  description="$(IFS=, && echo "${sources[*]}")"
  description="${description//,/, }"
  if [[ -n "${deb_tags}" ]]; then
    apt_index "${id}" "${base}" "${description}"
  fi
  if [[ -n "${rpm_tags}" ]]; then
    rpm_repo "${id}" "${base}"
  fi
  if [[ -n "${apk_tags}" ]]; then
    if [[ -z "${APK_KEY:-}" ]]; then
      echo "::error::${id} has .apk assets: set apk-private-key, or leave apk out of formats"
      exit 1
    fi
    if [[ "${APK_KEY_GIVEN:-true}" != true ]]; then
      echo "::warning::${id} has .apk assets and apk-private-key is not set: this run signs with a throwaway key, publishing needs apk-private-key, or apk left out of formats"
    fi
    apk_repo "${id}"
  fi
  printf '%s\n' "${state}" >"${site}/state/${id}.txt"
  changed+=("${id}")
done

if [[ "${indexed}" -eq 0 ]]; then
  echo "::error::no releases with assets of the formats ${formats[*]} in any repository"
  exit 1
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "changed=${changed[*]}" >>"${GITHUB_OUTPUT}"
fi
