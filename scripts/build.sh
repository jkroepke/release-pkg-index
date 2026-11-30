#!/usr/bin/env bash
# Builds APT and RPM indexes for the published releases of one or more GitHub
# repositories. Packages are never copied: every index entry points at the .deb or .rpm
# asset of the release it belongs to.
#
#   scripts/build.sh <site> <apt-out>
#
# <site> is the GitHub Pages site (a checkout of the Pages branch, empty on the first
# run). For every repository <id> (its name without the owner) it gets:
#   rpm/<id>/repodata/          the merged RPM repository; each package carries an
#                               xml:base of its release download URL
#   rpm/<id>/releases/<tag>/    the RPM metadata of one release (cache)
#   apt/<id>/releases/<tag>.Packages  the APT stanzas of one release (cache)
#   apt/<id>/Packages, ...      the APT index, in the apt modes pages-raw and mirror
#   apt/<id>/mirrors.txt        the mirror list, in the apt mode mirror
#   apt/<id>.sources, rpm/<id>.repo, gpg.asc
#   apk/<id>/<arch>/Packages.adb, apk/<id>.list, apk/<key name>  see scripts/apk-index.sh
#   state/<id>.txt              the settings and release assets the indexes were built
#                               from
# A run only downloads the packages of releases it has no metadata for yet and skips a
# repository whose release assets did not change. A re-uploaded asset gets a new ID and
# so triggers a rebuild.
#
# <apt-out>/<id>/ gets the APT index (Packages, Packages.xz, Release, InRelease,
# Release.gpg) of every repository that was rebuilt. scripts/publish.sh uploads it as the
# release <prefix><id> in the apt mode release-assets; the other modes keep a copy in
# <site>. The smoke test reads it from there.
#
# Every APT index is a flat repository whose Filename points at github.com:
# [<owner>/]<repo>/releases/download/<tag>/<file>.deb, see apt_base. Only the place apt
# reads the index from differs between the modes; see the README.
#
# Environment:
#   REPOSITORIES        owner/repo entries, separated by whitespace (required)
#   GITHUB_REPOSITORY   the repository that publishes the indexes, owner/name (required)
#   APT_MODE            mirror (default), release-assets or pages-raw
#   APT_RELEASE_PREFIX  tag prefix of the APT index releases (default apt-)
#   PAGES_BRANCH        the Pages branch, for pages-raw (default gh-pages)
#   PAGES_URL           URL of the Pages site (default https://<owner>.github.io/<name>)
#   TAG_PATTERN         jq regex the release tags must match
#                       (default ^v[0-9]+\.[0-9]+\.[0-9]+$)
#   MIN_VERSION         oldest release tag to index, compared with sort -V (optional)
#   EXCLUDE_ASSETS      jq regex; assets whose name matches stay out (optional)
#   SKIP_UNSIGNED_RPMS  true (default) leaves unsigned RPMs out, gpgcheck=1 refuses them
#   RPM_PRIORITY        priority= line of the .repo files (optional)
#   PUBLIC_KEY          armored public key file to publish as gpg.asc (required)
#   GPG_FINGERPRINT     key that signs InRelease, Release.gpg and repomd.xml.asc; unset
#                       builds unsigned indexes
#   GPG_PASSPHRASE      passphrase of that key
#   GITHUB_TOKEN        optional, for the GitHub API rate limit
#   GITHUB_API_URL      default https://api.github.com
#   APK_KEY, APK_KEY_NAME, APK_IMAGE  for the apk indexes, see scripts/apk-index.sh
#   FORCE               true rebuilds every repository even if its releases did not change
set -euo pipefail
shopt -s nullglob

usage="usage: scripts/build.sh <site> <apt-out>"
site="$(realpath "${1:?${usage}}")"
apt_out="$(realpath -m "${2:?${usage}}")"
repositories="${REPOSITORIES:?REPOSITORIES is required}"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
owner="${repository%%/*}"
name="${repository#*/}"
apt_mode="${APT_MODE:-mirror}"
apt_release_prefix="${APT_RELEASE_PREFIX:-apt-}"
branch="${PAGES_BRANCH:-gh-pages}"
pages_url="${PAGES_URL:-https://${owner,,}.github.io/${name}}"
pages_url="${pages_url%/}"
tag_pattern="${TAG_PATTERN:-^v[0-9]+\\.[0-9]+\\.[0-9]+$}"
min_version="${MIN_VERSION:-}"
exclude_assets="${EXCLUDE_ASSETS:-}"
skip_unsigned_rpms="${SKIP_UNSIGNED_RPMS:-true}"
rpm_priority="${RPM_PRIORITY:-}"
public_key="$(realpath "${PUBLIC_KEY:?PUBLIC_KEY is required}")"
api_url="${GITHUB_API_URL:-https://api.github.com}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

case "${apt_mode}" in
release-assets | pages-raw | mirror) ;;
*)
  echo "::error::unknown apt mode ${apt_mode}, use release-assets, pages-raw or mirror"
  exit 1
  ;;
esac

curl_args=(--fail --silent --show-error --location --retry 5 --retry-all-errors)
api_args=(-H "Accept: application/vnd.github+json")
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  api_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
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
    out="$(curl "${curl_args[@]}" "${api_args[@]}" \
      "${api_url}/repos/${repo}/releases?per_page=100&page=${page}")"
    [[ "$(jq length <<<"${out}")" != 0 ]] || break
    jq -r --arg tags "${tag_pattern}" --arg exclude "${exclude_assets}" '
      .[] | select(.draft == false and .prerelease == false and (.tag_name | test($tags)))
      | .tag_name as $tag | .assets[]
      | select(.name | test("\\.(deb|rpm|apk)$"))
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

# Downloads the assets of one release with the given extension into a directory.
download() {
  local tag="$1" ext="$2" dir="$3" assets="$4"
  mkdir -p "${dir}"
  awk -v tag="${tag}" -v ext="${ext}" '$1 == tag && $2 ~ ("\\." ext "$") { print $3 }' <<<"${assets}" |
    while read -r url; do
      curl "${curl_args[@]}" -o "${dir}/${url##*/}" "${url}"
    done
}

# apt resolves a flat repository's Filename relative to the URI. The URI is
# https://github.com/<owner>/ when the repository has the owner of this repository, so the
# paths stay short and the .sources of earlier single-owner setups keep working, and
# https://github.com/ otherwise.
apt_base() {
  local repo="$1"
  if [[ "${repo%%/*}" == "${owner}" ]]; then
    echo "https://github.com/${owner}/"
  else
    echo "https://github.com/"
  fi
}

# Where apt reads the index from, as the URIs and Suites of the .sources file.
apt_uri() {
  local id="$1" repo="$2"
  case "${apt_mode}" in
  release-assets | pages-raw) apt_base "${repo}" ;;
  mirror) echo "mirror+${pages_url}/apt/${id}/mirrors.txt" ;;
  esac
}
apt_suite() {
  local id="$1" repo="$2" base suite
  base="$(apt_base "${repo}")"
  case "${apt_mode}" in
  release-assets) suite="${owner}/${name}/releases/download/${apt_release_prefix}${id}/" ;;
  pages-raw) suite="${owner}/${name}/raw/${branch}/apt/${id}/" ;;
  mirror) suite="./" ;;
  esac
  # Relative to the URI.
  echo "${suite#"${base#https://github.com/}"}"
}

apt_index() {
  local id="$1" repo="$2" tags="$3" assets="$4"
  local tag cached cache="${site}/apt/${id}/releases" dir="${apt_out}/${id}" archs base
  base="$(apt_base "${repo}")"
  mkdir -p "${cache}" "${dir}"
  for tag in ${tags}; do
    cached="${cache}/${tag}.Packages"
    [[ ! -s "${cached}" ]] || continue
    download "${tag}" deb "${work}/deb/${tag}" "${assets}"
    # Run in the parent directory, the stanzas get Filename: <tag>/<file>.deb.
    (cd "${work}/deb" && apt-ftparchive packages "${tag}") |
      sed "s#^Filename: #Filename: ${repo#"${base#https://github.com/}"}/releases/download/#" \
        >"${work}/Packages"
    mv "${work}/Packages" "${cached}"
    rm -rf "${work}/deb/${tag}"
  done
  # Releases that are gone upstream leave the index.
  for cached in "${cache}"/*.Packages; do
    tag="$(basename "${cached}" .Packages)"
    grep -qxF "${tag}" <<<"${tags}" || rm -f "${cached}"
  done
  # apt-ftparchive ends every stanza with an empty line.
  for tag in ${tags}; do
    cat "${cache}/${tag}.Packages"
  done >"${dir}/Packages"
  xz -9 --keep --force "${dir}/Packages"
  archs="$(awk '$1 == "Architecture:" && $2 != "all" { print $2 }' "${dir}/Packages" | sort -u | xargs)"
  (
    cd "${dir}"
    # Only the index files: in the Pages modes the directory also holds releases/.
    apt-ftparchive \
      -o "APT::FTPArchive::Release::Origin=${owner}" \
      -o "APT::FTPArchive::Release::Label=${id}" \
      -o "APT::FTPArchive::Release::Suite=$(apt_suite "${id}" "${repo}")" \
      -o "APT::FTPArchive::Release::Architectures=${archs}" \
      -o "APT::FTPArchive::Release::Description=${id} from ${repo}" \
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

  # The Pages modes serve the index from the site. Files of an earlier layout go.
  local pages="${site}/apt/${id}"
  find "${pages}" -mindepth 1 -maxdepth 1 -type f -delete
  case "${apt_mode}" in
  pages-raw | mirror)
    cp "${dir}"/* "${pages}/"
    ;;
  esac
  if [[ "${apt_mode}" == mirror ]]; then
    printf '%s/apt/%s/\ttype:index\n%s\ttype:deb\n' "${pages_url}" "${id}" "${base}" \
      >"${pages}/mirrors.txt"
  fi
  cat >"${site}/apt/${id}.sources" <<EOF
Types: deb
URIs: $(apt_uri "${id}" "${repo}")
Suites: $(apt_suite "${id}" "${repo}")
Signed-By:
${signed_by}
EOF
}

rpm_repo() {
  local id="$1" repo="$2" tags="$3" assets="$4"
  local tag meta rpm dir="${site}/rpm/${id}" base
  base="$(apt_base "${repo}")"
  # The per-release metadata of an earlier layout (xml:base of the release, no relative
  # path) can't be reused.
  if [[ "$(cat "${dir}/releases/.layout" 2>/dev/null)" != "${rpm_layout} ${base}" ]]; then
    rm -rf "${dir}/releases"
  fi
  mkdir -p "${dir}/releases"
  echo "${rpm_layout} ${base}" >"${dir}/releases/.layout"
  for tag in ${tags}; do
    meta="${dir}/releases/${tag}"
    [[ ! -s "${meta}/repodata/repomd.xml" ]] || continue
    download "${tag}" rpm "${work}/rpm/${tag}" "${assets}"
    if [[ "${skip_unsigned_rpms}" == true ]]; then
      for rpm in "${work}/rpm/${tag}"/*.rpm; do
        if [[ "$(rpm -qp --nosignature --qf '%{RSAHEADER:pgpsig}' "${rpm}")" == "(none)" ]]; then
          echo "${id}: ${rpm##*/} is not signed, skipping it"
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
      --location-prefix "${repo#"${base#https://github.com/}"}/releases/download/${tag}/" \
      --outputdir "${meta}" "${work}/rpm/${tag}"
    rm -rf "${work}/rpm/${tag}"
  done
  for meta in "${dir}/releases"/*/; do
    tag="$(basename "${meta}")"
    grep -qxF "${tag}" <<<"${tags}" || rm -rf "${meta}"
  done
  local merge=()
  for tag in ${tags}; do
    merge+=(--repo "file://${dir}/releases/${tag}/")
  done
  rm -rf "${work}/merged"
  # mergerepo_c keeps each package's xml:base. --all: every version, not only the newest.
  mergerepo_c --all --no-database --omit-baseurl --outputdir "${work}/merged" "${merge[@]}" >/dev/null
  rm -rf "${dir}/repodata"
  mv "${work}/merged/repodata" "${dir}/repodata"
  if [[ -n "${GPG_FINGERPRINT:-}" ]]; then
    sign --armor --detach-sign -o "${dir}/repodata/repomd.xml.asc" "${dir}/repodata/repomd.xml"
  fi
  {
    echo "[${owner}-${id}]"
    echo "name=${id} from ${owner}"
    echo "baseurl=${pages_url}/rpm/${id}/"
    echo "        ${base}"
    echo "enabled=1"
    echo "gpgcheck=1"
    echo "repo_gpgcheck=1"
    echo "gpgkey=${pages_url}/gpg.asc"
    if [[ -n "${rpm_priority}" ]]; then
      echo "priority=${rpm_priority}"
    fi
  } >"${site}/rpm/${id}.repo"
}

rpm_layout=2

# Repository names become directory names and tags; two owners with the same repository
# name would share them.
ids="$(for repo in ${repositories}; do echo "${repo#*/}"; done)"
if [[ -n "$(sort <<<"${ids}" | uniq -d)" ]]; then
  echo "::error::repository names must be unique: $(sort <<<"${ids}" | uniq -d | xargs)"
  exit 1
fi

mkdir -p "${site}/state" "${apt_out}"
cp "${public_key}" "${site}/gpg.asc"
touch "${site}/.nojekyll"

# A change of a setting that ends up in the indexes rebuilds them.
settings="# apt-mode=${apt_mode} prefix=${apt_release_prefix} branch=${branch} pages=${pages_url}"
settings+=" tags=${tag_pattern} min=${min_version} exclude=${exclude_assets}"
settings+=" unsigned=${skip_unsigned_rpms} priority=${rpm_priority}"
settings+=" key=$(sha256sum "${public_key}" | cut -d' ' -f1) rpm-layout=${rpm_layout}"
if [[ -n "${APK_KEY:-}" ]]; then
  settings+=" apk-key=$(sha256sum "${APK_KEY}" | cut -d' ' -f1) apk-key-name=${APK_KEY_NAME:-}"
fi

changed=()
for repo in ${repositories}; do
  if [[ ! "${repo}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "::error::${repo} is not an owner/repo entry"
    exit 1
  fi
  id="${repo#*/}"
  assets="$(releases "${repo}")"
  deb_tags="$(awk '$2 ~ /\.deb$/ { print $1 }' <<<"${assets}" | sort -uV)"
  rpm_tags="$(awk '$2 ~ /\.rpm$/ { print $1 }' <<<"${assets}" | sort -uV)"
  apk_tags="$(awk '$2 ~ /\.apk$/ { print $1 }' <<<"${assets}" | sort -uV)"
  if [[ -z "${deb_tags}" && -z "${rpm_tags}" && -z "${apk_tags}" ]]; then
    echo "::error::no releases with .deb, .rpm or .apk assets in ${repo}"
    exit 1
  fi
  state="$(printf '%s\n' "${settings}" && awk '{ print $1, $2, $4 }' <<<"${assets}")"
  if [[ "${FORCE:-false}" != true && -f "${site}/state/${id}.txt" ]] &&
    [[ "$(cat "${site}/state/${id}.txt")" == "${state}" ]]; then
    echo "${id}: unchanged"
    continue
  fi
  echo "${id}: building indexes for $(wc -w <<<"${deb_tags}") releases with .deb," \
    "$(wc -w <<<"${rpm_tags}") with .rpm, $(wc -w <<<"${apk_tags}") with .apk"
  if [[ -n "${deb_tags}" ]]; then
    apt_index "${id}" "${repo}" "${deb_tags}" "${assets}"
  fi
  if [[ -n "${rpm_tags}" ]]; then
    rpm_repo "${id}" "${repo}" "${rpm_tags}" "${assets}"
  fi
  if [[ -n "${apk_tags}" ]]; then
    if [[ -z "${APK_KEY:-}" ]]; then
      echo "::error::${repo} has .apk assets: set apk-private-key, or leave them out with exclude-assets"
      exit 1
    fi
    awk '$2 ~ /\.apk$/' <<<"${assets}" >"${work}/apk-assets.txt"
    PAGES_URL="${pages_url}" "${script_dir}/apk-index.sh" "${site}" "${id}" "${repo}" "${work}/apk-assets.txt"
  fi
  printf '%s\n' "${state}" >"${site}/state/${id}.txt"
  changed+=("${id}")
done

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "changed=${changed[*]}" >>"${GITHUB_OUTPUT}"
fi
