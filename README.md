# release-pkg-index

A GitHub Action that turns the `.deb`, `.rpm` and `.apk` assets of your GitHub releases
into signed APT, RPM and apk repositories, with every release installable, not only the
newest.

Only the indices are published. The packages stay where they are, in the releases:

- RPM: the repository metadata lives on GitHub Pages. Every package entry carries an
  `xml:base` of `https://github.com/<owner>/` and the rest of its release download URL,
  so dnf downloads it from the release. zypper ignores `xml:base`, gets a 404 on Pages and
  takes the second `baseurl` of the `.repo` file, `https://github.com/<owner>/`, which
  leads to the same URL.
- APT: a flat repository whose `Filename:` entries point at the release assets on
  github.com. Where apt reads the index from depends on the [APT mode](#apt-modes).
- apk (Alpine 3.23 and newer): an apk v3 index on Pages whose `pkgname-spec` is the
  release download URL, see [apk](#apk).

Nothing counts against the GitHub Pages size limits but a few kilobytes of metadata per
release, and the repository works without a server of its own.

## Usage

```yaml
on:
  # Started by the release workflow with `gh workflow run` once a release is published:
  # a release created with GITHUB_TOKEN starts no workflows.
  workflow_dispatch:
    inputs:
      force:
        description: Rebuild every index, also without new releases
        type: boolean
        default: false
  pull_request:

permissions: {}

jobs:
  package-repos:
    runs-on: ubuntu-26.04
    environment: ${{ github.event_name != 'pull_request' && 'Publish' || '' }}
    permissions:
      contents: write # gh-pages, and the APT index releases in the mode release-assets
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: jkroepke/release-pkg-index@<sha> # v1
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          publish: ${{ github.event_name != 'pull_request' }}
          force: ${{ inputs.force || false }}
          gpg-private-key: ${{ secrets.GPG_KEY }}
          gpg-passphrase: ${{ secrets.NFPM_PASSPHRASE }}
          gpg-fingerprint: 1F34F95B4F30BC5B06E0D7CC3F619F17002790D8
          public-key-file: packaging/gpg.asc
```

Turn on GitHub Pages for the `gh-pages` branch once the first run created it.

Several repositories in one place, for example community builds of several tools:

```yaml
      - uses: jkroepke/release-pkg-index@<sha> # v1
        with:
          repositories: |
            podman-container-tools-community/skopeo
            podman-container-tools-community/buildah
            podman-container-tools-community/podman
          apt-mode: release-assets
          rpm-priority: "10"
          site-files: packaging/site
          publish: ${{ github.event_name != 'pull_request' }}
          gpg-private-key: ${{ secrets.GPG_PRIVATE_KEY }}
          gpg-passphrase: ${{ secrets.GPG_PASSPHRASE }}
          gpg-fingerprint: 59E1335F8162F5DFFE1D4DA97243E2C2DA6280BC
          public-key-file: packaging/gpg.asc
```

Triggers, secrets, environments and permissions stay in your workflow; the action needs
no secrets of its own.

### What a run does

1. Checks out the Pages branch, which also holds the state of the last run.
2. Imports the signing key into a GNUPGHOME of its own. Runs that do not publish (pull
   requests) sign with a throwaway key instead, so they go through the same steps.
3. Lists the releases of every repository and skips a repository whose `.deb` and `.rpm`
   assets did not change. For the others it downloads only the packages of releases it
   has no metadata for yet, and builds and signs the indices.
4. Smoke test: installs the newest version a container can install and then the oldest
   one, in Debian and Fedora by default, from the new indices. A local server stands in
   for GitHub Pages; the packages still come from the real release assets.
5. With `publish: true`: uploads the APT index releases (mode `release-assets`), then
   pushes the Pages branch in one commit. If the upload fails, the state on the Pages
   branch stays old and the next run builds again.
6. Removes the key.

### Layout of the Pages site

For each repository `<repo>` (the name without the owner):

| Path | Content |
| --- | --- |
| `apt/<repo>.sources` | deb822 sources file for apt, with the key inline |
| `apt/<repo>/` | APT index (modes `mirror` and `pages-raw`), `mirrors.txt` (mode `mirror`), per-release cache |
| `rpm/<repo>.repo` | repository file for dnf and zypper |
| `rpm/<repo>/repodata/` | RPM repository metadata |
| `rpm/<repo>/releases/<tag>/` | per-release cache |
| `apk/<repo>.list` | the line for `/etc/apk/repositories.d/` |
| `apk/<repo>/<arch>/Packages.adb` | apk v3 index, with caches next to it |
| `apk/<key name>` | the apk public key |
| `state/<repo>.txt` | settings and release assets the indices were built from |
| `gpg.asc` | the public key |
| `index.html` | install instructions, with `create-index-page` |

## apk

apk-tools 3 (Alpine 3.23 and newer) can read an index from one place and the packages from
another: the index's `pkgname-spec` is a URL template with `${name}` and `${version}`.
The action derives it from the assets, so the release tag and the filenames must follow
from the package name and version, for example tag `v${version}` and file
`${name}_${version}_x86_64.apk` (GoReleaser's default). Packages that don't fit, and
`noarch` packages, are left out with a warning. There is one index per architecture.

```sh
wget -O /etc/apk/keys/<owner>.rsa.pub https://<owner>.github.io/<name>/apk/<owner>.rsa.pub
wget -O /etc/apk/repositories.d/<repo>.list https://<owner>.github.io/<name>/apk/<repo>.list
apk add <package>
```

The `.list` line points at `.../apk/<repo>/${APK_ARCH}/Packages.adb`; apk fills in the
architecture. apk v2 (Alpine 3.22 and older) can't use these repositories: its index
has no place for a download URL.

The indices are signed with an RSA key (`apk-private-key`), not the GPG key. Create one
with `openssl genrsa -out key.rsa 4096`. The packages themselves need no trusted
signature: the signed index pins their hashes. `apk mkndx` runs in an Alpine container
(`apk-image`). Packages already in the previous index are not downloaded again.

## APT modes

apt resolves a flat repository's `Filename:` relative to the repository URI and can't
take it from a different host. GitHub Pages can't redirect. So the index has to be read
through github.com, or apt has to be told to fetch the index and the packages from
different hosts. The modes differ only in that:

| `apt-mode` | apt reads the index from | Notes |
| --- | --- | --- |
| `mirror` (default) | GitHub Pages, through apt's [`mirror+`](https://manpages.debian.org/trixie/apt/apt-transport-mirror.1.en.html) method: `mirrors.txt` lists Pages as `type:index` and github.com as `type:deb` | No extra release and no redirect. Tested with apt 2.0 (Ubuntu 20.04) and newer. |
| `release-assets` | the assets of a release `apt-<repo>` in the publishing repository | Adds a release with a non-version tag. In a repository that also has real releases, it shows in the release list (it never becomes "Latest"), and tools that look for the previous tag, such as GoReleaser, may need to ignore it. |
| `pages-raw` | the Pages branch through `github.com/<owner>/<name>/raw/<branch>/` | Depends on github.com redirecting to raw.githubusercontent.com and on its caching. |

The URIs are `https://github.com/<owner>/` when the packaged repository has the owner of
the publishing repository, and `https://github.com/` otherwise.

The `.sources` files carry the key inline in `Signed-By:`, which needs apt 2.3 or newer
(Debian 12, Ubuntu 22.04). Older systems can put the key in a keyring file instead.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `repositories` | (required) | `owner/repo` entries, separated by whitespace or newlines. The repository names must be unique. |
| `apt-mode` | `mirror` | `mirror`, `release-assets` or `pages-raw`, see above. |
| `apt-release-prefix` | `apt-` | Tag prefix of the APT index releases (mode `release-assets`). |
| `publish` | `false` | `true` publishes. Anything else builds and tests with a throwaway key. |
| `force` | `false` | `true` rebuilds every index. Runs that do not publish always rebuild. |
| `gpg-private-key` | | Armored private key that signs the indices. Needed when publishing. |
| `gpg-passphrase` | | Its passphrase. |
| `gpg-fingerprint` | | Fingerprint of the signing key. Needed when publishing. |
| `public-key-file` | export of the signing key | Public key file published as `gpg.asc` and in the `.sources` files. It must hold the keys that sign the indices and the RPMs. Runs that do not publish add it to the throwaway key, so dnf can check the RPM signatures. |
| `tag-pattern` | `^v[0-9]+\.[0-9]+\.[0-9]+$` | jq regular expression the release tags must match. Drafts and prereleases are always left out. |
| `min-version` | | Oldest tag to index, for example `v1.6.0`, compared with `sort -V`. |
| `exclude-assets` | | jq regular expression; assets whose name matches stay out, for example `_amd64v[0-9]+\.` |
| `skip-unsigned-rpms` | `true` | Leaves unsigned RPMs out; the `.repo` files set `gpgcheck=1`. |
| `rpm-priority` | | `priority=` of the `.repo` files, for example `10` to win over the distribution's packages. |
| `pages-branch` | `gh-pages` | The branch GitHub Pages serves. |
| `pages-url` | `https://<owner>.github.io/<name>` | URL of the Pages site, for a custom domain. |
| `site-files` | | Directory whose content is copied to the root of the site, for example an `index.html`. |
| `create-index-page` | `false` | `true` writes an `index.html` with install instructions for each repository and format, copy buttons, and the signing keys. A `site-files` `index.html` wins. |
| `smoke-test` | `true` | Installs every rebuilt repository's packages in containers. |
| `smoke-test-deb-images` | `docker.io/library/debian:trixie` | Images for the APT test. Empty skips it. |
| `smoke-test-rpm-images` | `registry.fedoraproject.org/fedora:43` | Images for the RPM test, with dnf or zypper (for example `docker.io/opensuse/leap:15.6`). Empty skips it. |
| `smoke-test-apk-images` | `docker.io/library/alpine:3.23` | Images for the apk test. Empty skips it. |
| `apk-private-key` | | RSA private key (PEM, no passphrase) that signs the apk indices. Needed when publishing a repository with `.apk` assets. |
| `apk-key-name` | `<owner>.rsa.pub` | Filename of the apk public key on the site. |
| `apk-image` | `alpine:3.23` (pinned) | Image with apk-tools 3 that builds the apk indices. |
| `smoke-test-command` | `"$PACKAGE" --version` | Command run after each install. Empty runs nothing. |
| `token` | `${{ github.token }}` | For the API, the Pages branch and the APT releases. |

Outputs: `changed` (the repository names that were rebuilt) and `site` (the path of the
built site).

The action runs on Ubuntu runners; it installs `apt-utils`, `createrepo-c` and `rpm` if
they are missing. apk indices and the smoke test need Docker.

## Limits

- zypper downloads every package after a 404 on Pages; that costs one request.
- pacman can't work this way: a package's filename in the database can't contain a
  path, so the packages would have to sit next to the database.
- Packages of the same name, version and architecture in one release (for example amd64
  and amd64v2 builds) clash in an index; leave one out with `exclude-assets`.
- Every run lists all releases through the API. The token's rate limit is plenty for a
  few hundred releases.

## Development

The scripts in `scripts/` run outside of Actions too; see the comment at the top of each.
`.github/workflows/self-test.yaml` runs the action in every APT mode against
jkroepke/openvpn-auth-oauth2, without publishing.

## Related

- [ghr-pypi](https://pypi.org/project/ghr-pypi/) does the same for Python packages: a
  PyPI index for wheels in GitHub releases.
- [Reprox](https://github.com/leoherzog/reprox) builds APT and RPM indices from GitHub
  releases on request, as a Cloudflare Worker.
