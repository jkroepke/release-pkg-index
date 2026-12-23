[![CI](https://github.com/jkroepke/release-pkg-index/actions/workflows/ci.yaml/badge.svg)](https://github.com/jkroepke/release-pkg-index/actions/workflows/ci.yaml)
[![GitHub license](https://img.shields.io/github/license/jkroepke/release-pkg-index?style=flat&logo=github)](https://github.com/jkroepke/release-pkg-index/blob/main/LICENSE)
[![Current Release](https://img.shields.io/github/release/jkroepke/release-pkg-index.svg?style=flat&logo=github)](https://github.com/jkroepke/release-pkg-index/releases/latest)
[![GitHub Repo stars](https://img.shields.io/github/stars/jkroepke/release-pkg-index?style=flat&logo=github)](https://github.com/jkroepke/release-pkg-index/stargazers)
[![semantic-release](https://img.shields.io/badge/%20%20%F0%9F%93%A6%F0%9F%9A%80-semantic--release-e10079.svg)](https://github.com/semantic-release/semantic-release)

# release-pkg-index

⭐ Don't forget to star this repository! ⭐

## About

GitHub Action that turns the `.deb`, `.rpm` and `.apk` assets of your GitHub releases
into signed APT, RPM and apk repositories on GitHub Pages, with every release
installable, not only the newest.

Only the indices go to GitHub Pages: a few kilobytes of metadata per release. The
packages stay where they are, in the releases, and the repository needs no server of its
own.

---

- [Features](#features)
- [Prerequisites](#prerequisites)
- [Usage](#usage)
  - [Workflow](#workflow)
  - [Several repositories](#several-repositories)
  - [Package checks](#package-checks)
  - [apk repositories](#apk-repositories)
  - [Next to other content on GitHub Pages](#next-to-other-content-on-github-pages)
- [Install from the repositories](#install-from-the-repositories)
- [Customizing](#customizing)
  - [Inputs](#inputs)
  - [Outputs](#outputs)
- [How it works](#how-it-works)
  - [What a run does](#what-a-run-does)
  - [APT](#apt)
  - [RPM](#rpm)
  - [apk](#apk)
  - [Layout of the Pages site](#layout-of-the-pages-site)
- [Security](#security)
- [Limits](#limits)
- [Versioning](#versioning)
- [Development](#development)
- [Related](#related)
- [License](#license)

## Features

- APT (Debian, Ubuntu), RPM (Fedora, RHEL and its rebuilds, Amazon Linux, openSUSE) and
  apk v3 (Alpine 3.23 and newer) repositories from the same release assets
- Every release installable, also older ones, back to `min-version`
- Packages are downloaded from the releases; GitHub Pages holds only the indices
- Indices signed with your GPG key (APT, RPM) and RSA key (apk)
- Only new or changed releases are downloaded; unchanged repositories are skipped
- Smoke test before publishing: installs the newest and the oldest version in containers
- Pull requests build and test with a throwaway key, without secrets
- Commits to the Pages branch through the GitHub API, signed by GitHub (Verified)
- `.sources`, `.repo` and `.list` files, and an optional `index.html` with install
  instructions
- Several repositories, also of other owners, on one site, each on its own or all in
  one repository
- Optional checks before a package enters a signed index: its signature against your
  keys, and its name against the names its repository may contribute

## Prerequisites

1. Releases with `.deb`, `.rpm` or `.apk` assets and tags like `v1.2.3` (see
   `tag-pattern`).
2. A GPG key that signs the indices. Store the armored private key as a secret, for
   example `GPG_PRIVATE_KEY`, and its passphrase as `GPG_PASSPHRASE`:

   ```shell
   gpg --armor --export-secret-key <fingerprint>
   ```

   Commit the public key, for example as `packaging/gpg.asc`, so pull request runs can
   use it without the secret. If your RPMs are signed with another key, put both keys in
   that file.

3. For `.apk` assets: an RSA key, stored as a secret, for example `APK_PRIVATE_KEY`:

   ```shell
   openssl genrsa -out key.rsa 4096
   ```

4. An environment, for example `Publish`, that holds the secrets. Under deployment
   branches and tags, allow the default branch and the release tags, for example `v*`: a
   `release` event runs on the release tag, so with only the default branch allowed,
   GitHub refuses the job ("Tag is not allowed to deploy"). Protect those tags with a
   ruleset, so only maintainers can create them.
5. After the first run: turn on GitHub Pages for the `gh-pages` branch, and protect the
   branch, see [Security](#security).

## Usage

### Workflow

```yaml
name: packages

on:
  # A release published in this repository. A release created with GITHUB_TOKEN (for
  # example by GoReleaser in another workflow) starts no workflows: then create it with a
  # GitHub App or personal access token, or start this workflow from the release workflow
  # with `gh workflow run`, or call it there as a reusable workflow (workflow_call).
  release:
    types: [published]
  workflow_dispatch:
    inputs:
      force:
        description: Rebuild every index, also without new releases
        type: boolean
        default: false
  # A safety net for a missed release event, and for the releases of other repositories;
  # a run without changes ends early.
  schedule:
    - cron: "17 4 * * *"
  pull_request:

permissions: {}

# Two publishing runs at once would both commit to the Pages branch, and the second one
# fails: every run that publishes shares one group. Each pull request gets its own. A new
# run cancels the running one: it builds from all releases anyway, and a publish cut short
# has only added files that nothing points to yet.
concurrency:
  group: ${{ github.workflow }}-${{ github.event_name == 'pull_request' && github.ref || 'publish' }}
  cancel-in-progress: true

jobs:
  # Pull requests build and test with a throwaway key and a read-only token.
  test:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - name: Checkout
        uses: actions/checkout@v7
        with:
          persist-credentials: false

      - name: Build and test the package indices
        uses: jkroepke/release-pkg-index@v1
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          public-key-file: packaging/gpg.asc

  publish:
    if: github.event_name != 'pull_request'
    runs-on: ubuntu-latest
    environment: Publish
    permissions:
      contents: write # the gh-pages branch
    steps:
      - name: Checkout
        uses: actions/checkout@v7
        with:
          persist-credentials: false

      - name: Publish the package indices
        uses: jkroepke/release-pkg-index@v1
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          publish: true
          force: ${{ inputs.force }}
          gpg-private-key: ${{ secrets.GPG_PRIVATE_KEY }}
          gpg-passphrase: ${{ secrets.GPG_PASSPHRASE }}
          gpg-fingerprint: 1F34F95B4F30BC5B06E0D7CC3F619F17002790D8
          public-key-file: packaging/gpg.asc
```

Triggers, secrets, environments and permissions stay in your workflow; the action needs
no secrets of its own. Pin the action to a commit SHA if your policy asks for it:
`jkroepke/release-pkg-index@<sha> # v1.2.3`.

### Several repositories

Community builds of several tools in one place. The `publish` job of the
[workflow](#workflow) becomes this; the `test` job takes the same `repositories`,
`rpm-priority` and `site-files`, without `publish` and the secrets:

```yaml
      - name: Publish the package indices
        uses: jkroepke/release-pkg-index@v1
        with:
          repositories: |
            podman-container-tools-community/skopeo
            podman-container-tools-community/buildah
            podman-container-tools-community/podman
          rpm-priority: "10"
          site-files: packaging/site
          publish: true
          force: ${{ inputs.force }}
          gpg-private-key: ${{ secrets.GPG_PRIVATE_KEY }}
          gpg-passphrase: ${{ secrets.GPG_PASSPHRASE }}
          gpg-fingerprint: 59E1335F8162F5DFFE1D4DA97243E2C2DA6280BC
          public-key-file: packaging/gpg.asc
```

The repository names (without the owner) must be unique; they name the repositories on
the site, and users install one `.sources` or `.repo` file per tool.

With `name`, all of them share one repository of that name instead, and one `.sources`,
`.repo` and `.list` file installs every tool:

```yaml
        with:
          repositories: |
            podman-container-tools-community/skopeo
            podman-container-tools-community/buildah
            podman-container-tools-community/podman
          name: podman-tools
```

The APT and RPM repositories each have one index for all of them. An apk v3 index takes
one download URL template per architecture, so the apk repository has an index per
repository, and its `.list` file a line for each. Changing `name` later moves the
repositories on the site: the `.sources`, `.repo` and `.list` files users installed
before stop working.

### Package checks

The action signs the indices, and apt trusts a signed index alone: it never checks the
signature inside a `.deb`. Without the checks below, whoever can upload a release asset
to any of the `repositories` gets their package into your signed index, although they
never held your key: a collaborator, or any workflow of that repository that runs with
`contents: write`. dnf checks the RPM signatures against `gpg.asc`, but
`skip-unsigned-rpms` only asks whether an RPM is signed at all, not by whom.

If your packages are signed, as nfpm and GoReleaser do with a `_gpgorigin` member in
the `.deb` and a header signature in the `.rpm`, turn on `verify-package-signatures`. It
checks every `.deb` and `.rpm` against the keys in `public-key-file`, and leaves out, with
a warning, every package that no key of that file signed: unsigned ones, ones signed
with another or a revoked key, and ones changed after signing. It also does what `skip-unsigned-rpms`
does. It is off by default, since `.deb` files are often unsigned; it doesn't cover
`.apk` files.

A release can also carry a package of any name: one that another of your repositories
provides, or a distribution package such as `openssl` with a high epoch. With
`rpm-priority`, your repository even wins over the distribution for every name it holds.
So restrict each repository to its own packages: a colon after an entry of
`repositories`, then the names, separated by commas or spaces; `*` matches any
characters. A package with another name is left out with a warning, in every format. An
entry without a colon contributes any package, as before.

```yaml
        with:
          repositories: |
            podman-container-tools-community/skopeo: skopeo
            podman-container-tools-community/buildah: buildah
            podman-container-tools-community/podman: podman
            podman-container-tools-community/netavark: netavark
            podman-container-tools-community/aardvark-dns: aardvark-dns
            podman-container-tools-community/containers-common: containers-common
          name: podman-tools
          rpm-priority: "10"
          verify-package-signatures: true
          public-key-file: packaging/gpg.asc
```

The name is the one that both dpkg and the APT index read from a `.deb`; a package that gives
them different names is left out, and so is one with extra archive members that its
signature doesn't cover. If the checks leave out every package of a repository in one
format, for example since its `.deb` files are unsigned or a name has a typo, the run fails
and the published site stays as it is: correct the settings, or leave the format out of
`formats`.

Both checks run in the build, so pull requests, with their throwaway key, run them too.
The cached metadata of a release on the Pages branch records the allowed names and the
key file it was checked with: turning a check on or off, or changing the names or the
key file, downloads and checks its packages again.

### apk repositories

`.apk` assets need the RSA key when publishing. Leave `apk` out of `formats` if the
`.apk` assets need no index:

```yaml
      - name: Publish the package indices
        uses: jkroepke/release-pkg-index@v1
        with:
          repositories: goreleaser/goreleaser
          publish: true
          gpg-private-key: ${{ secrets.GPG_PRIVATE_KEY }}
          gpg-fingerprint: <fingerprint>
          apk-private-key: ${{ secrets.APK_PRIVATE_KEY }}
```

### Next to other content on GitHub Pages

With `site-path`, the action owns only that directory of the Pages branch, and the rest
of the branch, Jekyll included, stays as it is. For the repository `<owner>.github.io`
the site is served at `https://<owner>.github.io`; set `pages-url` for a custom domain.

```yaml
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          site-path: packages
          pages-url: https://packages.example.com/packages
```

## Install from the repositories

With `create-index-page: true` the site gets an `index.html` with these instructions for
every repository. `<pages>` is the Pages URL, for example
`https://jkroepke.github.io/release-pkg-index`.

APT (apt 2.3 or newer, Debian 12, Ubuntu 22.04):

```shell
curl -fsSL <pages>/apt/<repo>.sources |
  sudo tee /etc/apt/sources.list.d/<repo>.sources
sudo apt update
sudo apt install <package>
```

dnf:

```shell
sudo curl -fsSL -o /etc/yum.repos.d/<repo>.repo <pages>/rpm/<repo>.repo
sudo dnf install <package>
```

zypper:

```shell
sudo zypper addrepo <pages>/rpm/<repo>.repo
sudo zypper install <package>
```

apk (Alpine 3.23 and newer):

```shell
wget -O /etc/apk/keys/<owner>.rsa.pub <pages>/apk/<owner>.rsa.pub
wget -O /etc/apk/repositories.d/<repo>.list <pages>/apk/<repo>.list
apk add <package>
```

## Customizing

### Inputs

The following inputs can be used as `step.with` keys. A `Bool` input takes `true` or `false`, and anything else fails the run; empty is its default.

| Name | Type | Default | Description |
| --- | --- | --- | --- |
| `repositories` | List | (required) | `owner/repo` entries, separated by whitespace or newlines. The repository names must be unique. `owner/repo: name, name` restricts a repository to these package names, see [Package checks](#package-checks). |
| `name` | String | | One repository of this name for the packages of all `repositories`. Empty: one repository per entry, named after it. See [Several repositories](#several-repositories). |
| `publish` | Bool | `false` | `true` publishes. `false` builds and tests with a throwaway key. |
| `force` | Bool | `false` | `true` rebuilds every index and drops the per-release caches, so every package is downloaded again. Runs that do not publish always rebuild, from the caches. |
| `gpg-private-key` | String | | Armored private key that signs the indices. Needed when publishing. |
| `gpg-passphrase` | String | | Its passphrase. |
| `gpg-fingerprint` | String | | Fingerprint of the signing key. Needed when publishing. |
| `public-key-file` | String | export of the signing key | Public key file published as `gpg.asc` and in the `.sources` files. It must hold the keys that sign the indices and the RPMs; publishing fails if the signing key is missing. Runs that do not publish add it to the throwaway key, so dnf can check the RPM signatures. |
| `formats` | List | `apt rpm apk` | The indices to build. The index of a format left out leaves the site. |
| `tag-pattern` | String | `^v[0-9]+\.[0-9]+\.[0-9]+$` | jq regular expression the release tags must match. Drafts and prereleases are always left out. A matching tag with a slash fails the run. |
| `min-version` | String | | Oldest tag to index, for example `v1.6.0`, compared with `sort -V`. |
| `exclude-assets` | String | | jq regular expression; assets whose name matches stay out, for example `_amd64v[0-9]+\.` |
| `skip-unsigned-rpms` | Bool | `true` | Leaves unsigned RPMs out; the `.repo` files set `gpgcheck=1`. |
| `verify-package-signatures` | Bool | `false` | `true` leaves out every `.deb` and `.rpm` that no key of `public-key-file` signed, which it needs. Includes `skip-unsigned-rpms`. See [Package checks](#package-checks). |
| `rpm-priority` | String | | `priority=` of the `.repo` files, for example `10` to win over the distribution's packages. |
| `pages-branch` | String | `gh-pages` | The branch GitHub Pages serves. |
| `pages-url` | String | `https://<owner>.github.io/<name>` | URL of the Pages site, for a custom domain. For the repository `<owner>.github.io` the default is `https://<owner>.github.io`. `site-path` is added to the default. |
| `site-path` | String | | Directory on the Pages branch that the action owns, for example `packages`, when the branch serves other content too. Empty: the whole branch, and the action writes a `.nojekyll` file. With a `site-path` it leaves Jekyll alone; Jekyll copies these files unchanged. |
| `site-files` | String | | Directory whose content is copied to `site-path`, for example an `index.html`. |
| `create-index-page` | Bool | `false` | `true` writes an `index.html` with install instructions for each repository and format, copy buttons, and the signing keys. A `site-files` `index.html` wins. Turned off again, the action removes the page it wrote. |
| `smoke-test` | Bool | `true` | Installs every rebuilt repository's packages in containers. |
| `smoke-test-deb-images` | List | `docker.io/library/debian:trixie` | Images for the APT test. Empty skips it. |
| `smoke-test-rpm-images` | List | `registry.fedoraproject.org/fedora:43` | Images for the RPM test, with dnf or zypper (for example `docker.io/opensuse/leap:15.6`). Empty skips it. |
| `smoke-test-apk-images` | List | `docker.io/library/alpine:3.23` | Images for the apk test. Empty skips it. |
| `smoke-test-command` | String | `"$PACKAGE" --version` | Command run after each install. Empty runs nothing. |
| `apk-private-key` | String | | RSA private key (PEM, no passphrase) that signs the apk indices. Needed when publishing a repository with `.apk` assets. |
| `apk-key-name` | String | `<owner>.rsa.pub` | Filename of the apk public key on the site. |
| `apk-image` | String | `alpine:3.23` (pinned) | Image with apk-tools 3 that builds the apk indices. |
| `token` | String | `${{ github.token }}` | For the API and the Pages branch. |

### Outputs

| Name | Type | Description |
| --- | --- | --- |
| `changed` | String | The names of the repositories on the site that were rebuilt (`name`, or the repository names), separated by spaces |
| `site` | String | The path of the built site |

The action runs on Ubuntu runners. It installs `apt-utils`, `createrepo-c`, `rpm`, `jq`,
`xz-utils`, `zstd`, `gnupg`, `gpgv`, `openssl`, `python3`, `curl` and `git` if they are missing.
apk indices and the smoke test need Docker.

## How it works

### What a run does

1. Checks out the Pages branch, which also holds the state of the last run.
2. Imports the signing key into a GNUPGHOME of its own. Runs that do not publish (pull
   requests) sign with a throwaway key instead, so they go through the same steps.
3. Lists the releases of every repository and skips a repository whose assets and
   settings did not change. For the others it downloads only the packages of releases it
   has no metadata for yet, or whose assets changed (a new asset ID, an asset added
   later, a changed filter; with a warning), leaves out the packages that fail the
   [package checks](#package-checks), and builds and signs the indices.
   Repositories that left `repositories` leave the site.
4. Removes the keys: nothing after the build signs.
5. Smoke test: installs the newest version a container can install and then the oldest
   one, in Debian and Fedora by default, from the new indices. A local server stands in
   for GitHub Pages; the packages still come from the real release assets.
6. With `publish: true`: commits the changes to the Pages branch through the GitHub API
   (`createCommitOnBranch`), so GitHub signs each commit and it shows as Verified. A
   change of more than 10 MB becomes several commits, with the index files that point to
   the others in the last one. The commits fail if the branch moved since the checkout.

### APT

apt resolves a flat repository's `Filename:` relative to the repository URI and can't
take it from a different host, and GitHub Pages can't redirect. So the `.sources` file
uses apt's [`mirror+`](https://manpages.debian.org/trixie/apt/apt-transport-mirror.1.en.html)
method: `apt/<repo>/mirrors.txt` lists Pages as `type:index` and github.com as
`type:deb`, and apt reads the index from Pages and the packages from the releases.
Tested with apt 2.0 (Ubuntu 20.04) and newer.

The `Release` file sets `Acquire-By-Hash: yes`, which flat repositories support too: apt
fetches `Packages.xz` as `by-hash/SHA512/<hash>`, a file that never changes, so a cached
old `Packages` can't meet a new `InRelease`.

The `type:deb` URI is `https://github.com/<owner>/` when the packaged repository has the
owner of the publishing repository, and `https://github.com/` otherwise.

The `.sources` files carry the key inline in `Signed-By:`, which needs apt 2.3 or newer
(Debian 12, Ubuntu 22.04). Older systems can put the key in a keyring file instead.

### RPM

The repository metadata lives on GitHub Pages. Every package entry carries an `xml:base`
of `https://github.com/<owner>/` and the rest of its release download URL, so dnf
downloads it from the release. zypper ignores `xml:base`, gets a 404 on Pages and takes
the second mirror of the repository's mirror list, `https://github.com/<owner>/`, which
leads to the same URL.

The `.repo` file refers to a mirror list instead of a `baseurl`. The list points to a
snapshot folder that holds one build's `repomd.xml`, its signature and the metadata, and
never changes. Tested with Fedora 43, Rocky Linux 9, Amazon Linux 2027, openSUSE Leap
15.6 and Tumbleweed.

### apk

apk-tools 3 (Alpine 3.23 and newer) can read an index from one place and the packages from
another: the index's `pkgname-spec` is a URL template with `${name}` and `${version}`.
The action derives it from the assets, so the release tag and the filenames must follow
from the package name and version, for example tag `v${version}` and file
`${name}_${version}_x86_64.apk` (GoReleaser's default). Packages that don't fit, and
`noarch` packages, are left out with a warning. There is one index per architecture.

The `.list` line points at `.../apk/<repo>/${APK_ARCH}/Packages.adb`; apk fills in the
architecture. apk v2 (Alpine 3.22 and older) can't use these repositories: its index
has no place for a download URL.

The indices are signed with an RSA key (`apk-private-key`), not the GPG key. The
packages themselves need no trusted signature: the signed index pins their hashes.
`apk mkndx` runs in an Alpine container (`apk-image`). Packages already in the previous
index are not downloaded again.

### Layout of the Pages site

Everything is under `site-path` (the root of the branch by default). For each repository
`<repo>` (the name without the owner), or for `name` alone:

| Path | Content |
| --- | --- |
| `apt/<repo>.sources` | deb822 sources file for apt, with the key inline |
| `apt/<repo>/` | APT index, `by-hash/SHA512/` (the index files of the last three builds, listed in its `generations` file), `mirrors.txt`, per-release cache |
| `rpm/<repo>.repo` | repository file for dnf and zypper |
| `rpm/<repo>/mirrorlist` | The mirror list of the `.repo` file: the newest snapshot, then `https://github.com/<owner>/` |
| `rpm/<repo>/snapshots/<hash>/repodata/` | The RPM metadata of each of the last three builds, never changed once written; `snapshots/generations` lists them |
| `rpm/<repo>/repodata/` | The newest RPM metadata, with the files of the last three builds (listed in `repodata/generations`), and `repomd.xml.key`, for `zypper addrepo` with the URL and older `.repo` files |
| `rpm/<repo>/releases/<tag>/` | per-release cache; with `name` in `sources/<source>/<tag>/`, also for APT |
| `apk/<repo>.list` | the line for `/etc/apk/repositories.d/` |
| `apk/<repo>/<arch>/Packages.adb` | apk v3 index, with caches next to it; with `name` `apk/<name>/<source>/<arch>/Packages.adb` per repository |
| `apk/<key name>` | the apk public key |
| `state/<repo>.txt` | settings and release assets the indices were built from |
| `state/site-files.list` | the files that `site-files`, `.nojekyll` and `create-index-page` added, so the ones no longer added leave the site |
| `gpg.asc` | the public key |
| `index.html` | install instructions, with `create-index-page` |
| `.nojekyll` | turns Jekyll off; at the root of the branch, only without `site-path` |

## Security

- The action signs an index entry for every package of the releases unless
  `verify-package-signatures` and allowed names restrict them, see
  [Package checks](#package-checks).
- The packages are not copied, but their hashes are in the signed indices, so a release
  asset replaced later fails to install until the next run picks it up again (with a
  warning).
- The Pages branch is an input to the signature: the per-release metadata cached there
  goes into the next signed index unchecked. Whoever can push to it can get a package
  entry of their choice signed, and that includes every collaborator with write access
  and every workflow of the repository that runs with `contents: write`: a ruleset
  can't tell the publishing workflow's `GITHUB_TOKEN` from another one's. Protect the
  branch with a ruleset against force pushes and deletion, set the repository's default
  workflow permissions to read, grant `contents: write` only to the publishing job,
  review changes to workflows, and keep pull request runs on a read-only token, as in
  the [workflow](#workflow). A run with `force: true` drops the caches and rebuilds the
  indices from the release assets.
- The branch can't reach the keys themselves: the action checks it out without symbolic
  links and stops when its directory holds one, so nothing it writes leaves the
  checkout. The keys, and the passphrase that gpg-agent keeps, are removed right after
  the build, before the smoke test installs the packages.
- Keep the signing key in an environment (`Publish` in the example) that only the
  default branch and the release tags can use.
- GitHub signs the commits on the Pages branch, also the one that creates it on the
  first run, so a ruleset can require signed commits.

## Limits

- zypper downloads every package after a 404 on Pages; that costs one request.
- pacman can't work this way: a package's filename in the database can't contain a
  path, so the packages would have to sit next to the database.
- Packages of the same name, version and architecture in one release (for example amd64
  and amd64v2 builds) clash in an index; leave one out with `exclude-assets`.
- GitHub Pages lets clients cache every file for 10 minutes. apt and dnf fetch the
  index files by their hash, and the files of the last three builds stay, so a new
  `InRelease` or `repomd.xml` never meets an old file it lists. `repomd.xml` and its
  signature `repomd.xml.asc` are two files, though, which a cache could serve from two
  builds. So the `.repo` file refers to a mirror list, which points to a snapshot
  folder that holds one build's `repomd.xml`, signature and metadata and never changes.
  A cached mirror list points to an earlier snapshot, which stays for three builds:
  clients get metadata a few minutes old, never a mismatched signature. The mirror list
  isn't signed; changing it can only point clients to an older signed snapshot, as an
  old cached `repomd.xml` would. `repodata/` gives up that guarantee, for clients that
  read it directly. The `.repo` files also set `skip_if_unavailable=1`, so dnf 4 (RHEL 9)
  skips only this repository when it is unreachable instead of failing for all of them.
- Every run lists all releases through the API. The token's rate limit is plenty for a
  few hundred releases.

## Versioning

Releases follow [semantic versioning](https://semver.org) and are immutable. The major
tag, for example `v1`, moves to the newest release of that major version: `@v1` gets
fixes and new features, never a breaking change.

## Development

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request: it has the
required checks, the pull request conventions and the AI guidance. Report security
issues as described in [SECURITY.md](SECURITY.md).

## Related

- [ghr-pypi](https://pypi.org/project/ghr-pypi/) does the same for Python packages: a
  PyPI index for wheels in GitHub releases.
- [Reprox](https://github.com/leoherzog/reprox) builds APT and RPM indices from GitHub
  releases on request, as a Cloudflare Worker.

## License

Apache License 2.0. See [LICENSE](LICENSE) for more details.
