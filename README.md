# release-pkg-index

A GitHub Action that turns the `.deb`, `.rpm` and `.apk` assets of your GitHub releases
into signed APT, RPM and apk repositories, with every release installable, not only the
newest.

Only the indices are published. The packages stay where they are, in the releases:

- RPM: the repository metadata lives on GitHub Pages. Every package entry carries an
  `xml:base` of `https://github.com/<owner>/` and the rest of its release download URL,
  so dnf downloads it from the release. zypper ignores `xml:base`, gets a 404 on Pages and
  takes the second mirror of the repository's mirror list, `https://github.com/<owner>/`,
  which leads to the same URL.
- APT: a flat repository on Pages whose `Filename:` entries point at the release assets
  on github.com. apt's `mirror+` method reads it, see [APT](#apt).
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
  # A safety net for a missed dispatch; a run without changes ends early.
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
    runs-on: ubuntu-26.04
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: jkroepke/release-pkg-index@<sha> # v1
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          public-key-file: packaging/gpg.asc

  publish:
    if: github.event_name != 'pull_request'
    runs-on: ubuntu-26.04
    environment: Publish
    permissions:
      contents: write # the gh-pages branch
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: jkroepke/release-pkg-index@<sha> # v1
        with:
          repositories: jkroepke/openvpn-auth-oauth2
          publish: true
          force: ${{ inputs.force }}
          gpg-private-key: ${{ secrets.GPG_KEY }}
          gpg-passphrase: ${{ secrets.NFPM_PASSPHRASE }}
          gpg-fingerprint: 1F34F95B4F30BC5B06E0D7CC3F619F17002790D8
          public-key-file: packaging/gpg.asc
```

Turn on GitHub Pages for the `gh-pages` branch once the first run created it, and
protect it, see [Security](#security).

Several repositories in one place, for example community builds of several tools. The
`publish` job of the example above becomes this; the `test` job takes the same
`repositories`, `rpm-priority` and `site-files`, without `publish` and the secrets:

```yaml
      - uses: jkroepke/release-pkg-index@<sha> # v1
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

Triggers, secrets, environments and permissions stay in your workflow; the action needs
no secrets of its own.

### What a run does

1. Checks out the Pages branch, which also holds the state of the last run.
2. Imports the signing key into a GNUPGHOME of its own. Runs that do not publish (pull
   requests) sign with a throwaway key instead, so they go through the same steps.
3. Lists the releases of every repository and skips a repository whose assets and
   settings did not change. For the others it downloads only the packages of releases it
   has no metadata for yet, or whose assets changed (a new asset ID, an asset added
   later, a changed filter; with a warning), and builds and signs the indices.
   Repositories that left `repositories` leave the site.
4. Smoke test: installs the newest version a container can install and then the oldest
   one, in Debian and Fedora by default, from the new indices. A local server stands in
   for GitHub Pages; the packages still come from the real release assets.
5. With `publish: true`: commits the changes to the Pages branch through the GitHub API
   (`createCommitOnBranch`), so GitHub signs each commit and it shows as Verified. A
   large change, like the first run over many releases, becomes several commits, with
   the index files that point to the others in the last one. The commits fail if the
   branch moved since the checkout.
6. Removes the key.

### Layout of the Pages site

Everything is under `site-path` (the root of the branch by default). For each repository
`<repo>` (the name without the owner):

| Path | Content |
| --- | --- |
| `apt/<repo>.sources` | deb822 sources file for apt, with the key inline |
| `apt/<repo>/` | APT index, `by-hash/` (the index files of the last three builds), `mirrors.txt`, per-release cache |
| `rpm/<repo>.repo` | repository file for dnf and zypper |
| `rpm/<repo>/mirrorlist` | The mirror list of the `.repo` file: the newest snapshot, then `https://github.com/<owner>/` |
| `rpm/<repo>/snapshots/<hash>/repodata/` | The RPM metadata of each of the last three builds, never changed once written |
| `rpm/<repo>/repodata/` | The newest RPM metadata, with the files of the last three builds, and `repomd.xml.key`, for `zypper addrepo` with the URL and older `.repo` files |
| `rpm/<repo>/releases/<tag>/` | per-release cache |
| `apk/<repo>.list` | the line for `/etc/apk/repositories.d/` |
| `apk/<repo>/<arch>/Packages.adb` | apk v3 index, with caches next to it |
| `apk/<key name>` | the apk public key |
| `state/<repo>.txt` | settings and release assets the indices were built from |
| `state/site-files.list` | the files `site-files` added, so the ones removed there leave the site |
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

## APT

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

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `repositories` | (required) | `owner/repo` entries, separated by whitespace or newlines. The repository names must be unique. |
| `publish` | `false` | `true` publishes. Anything else builds and tests with a throwaway key. |
| `force` | `false` | `true` rebuilds every index and drops the per-release caches, so every package is downloaded again. Runs that do not publish always rebuild, from the caches. |
| `gpg-private-key` | | Armored private key that signs the indices. Needed when publishing. |
| `gpg-passphrase` | | Its passphrase. |
| `gpg-fingerprint` | | Fingerprint of the signing key. Needed when publishing. |
| `public-key-file` | export of the signing key | Public key file published as `gpg.asc` and in the `.sources` files. It must hold the keys that sign the indices and the RPMs. Runs that do not publish add it to the throwaway key, so dnf can check the RPM signatures. |
| `tag-pattern` | `^v[0-9]+\.[0-9]+\.[0-9]+$` | jq regular expression the release tags must match. Drafts and prereleases are always left out. |
| `min-version` | | Oldest tag to index, for example `v1.6.0`, compared with `sort -V`. |
| `formats` | `apt rpm apk` | The indices to build. The index of a format left out leaves the site, for example `apt rpm` for a repository whose `.apk` assets need no index. |
| `exclude-assets` | | jq regular expression; assets whose name matches stay out, for example `_amd64v[0-9]+\.` |
| `skip-unsigned-rpms` | `true` | Leaves unsigned RPMs out; the `.repo` files set `gpgcheck=1`. |
| `rpm-priority` | | `priority=` of the `.repo` files, for example `10` to win over the distribution's packages. |
| `pages-branch` | `gh-pages` | The branch GitHub Pages serves. |
| `pages-url` | `https://<owner>.github.io/<name>` | URL of the Pages site, for a custom domain. For the repository `<owner>.github.io` the default is `https://<owner>.github.io`. `site-path` is added to the default. |
| `site-path` | | Directory on the Pages branch that the action owns, for example `packages`, when the branch serves other content too. Empty: the whole branch, and the action writes a `.nojekyll` file. With a `site-path` it leaves Jekyll alone; Jekyll copies these files unchanged. |
| `site-files` | | Directory whose content is copied to `site-path`, for example an `index.html`. |
| `create-index-page` | `false` | `true` writes an `index.html` with install instructions for each repository and format, copy buttons, and the signing keys. A `site-files` `index.html` wins. |
| `smoke-test` | `true` | Installs every rebuilt repository's packages in containers. |
| `smoke-test-deb-images` | `docker.io/library/debian:trixie` | Images for the APT test. Empty skips it. |
| `smoke-test-rpm-images` | `registry.fedoraproject.org/fedora:43` | Images for the RPM test, with dnf or zypper (for example `docker.io/opensuse/leap:15.6`). Empty skips it. |
| `smoke-test-apk-images` | `docker.io/library/alpine:3.23` | Images for the apk test. Empty skips it. |
| `apk-private-key` | | RSA private key (PEM, no passphrase) that signs the apk indices. Needed when publishing a repository with `.apk` assets. |
| `apk-key-name` | `<owner>.rsa.pub` | Filename of the apk public key on the site. |
| `apk-image` | `alpine:3.23` (pinned) | Image with apk-tools 3 that builds the apk indices. |
| `smoke-test-command` | `"$PACKAGE" --version` | Command run after each install. Empty runs nothing. |
| `token` | `${{ github.token }}` | For the API and the Pages branch. |

Outputs: `changed` (the repository names that were rebuilt) and `site` (the path of the
built site).

The action runs on Ubuntu runners; it installs `apt-utils`, `createrepo-c`, `rpm`, `jq`,
`xz-utils`, `zstd`, `gnupg`, `python3`, `curl` and `git` if they are missing. apk indices and the
smoke test need Docker.

## Security

- The packages are not copied, but their hashes are in the signed indices, so a release
  asset replaced later fails to install until the next run picks it up again (with a
  warning).
- The Pages branch is an input to the signature: the per-release metadata cached there
  goes into the next signed index unchecked. Whoever can push to it can get a package
  entry of their choice signed. Protect it with a ruleset that only the publishing
  workflow can push through, and keep pull request runs on a read-only token, as in the
  [example](#usage).
- Keep the signing key in an environment (`Publish` in the example) that only the
  default branch can use.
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

## Development

The scripts in `scripts/` run outside of Actions too; see the comment at the top of each.
`.github/workflows/self-test.yaml` runs the action against
jkroepke/openvpn-auth-oauth2 and goreleaser/goreleaser, without publishing.

## Related

- [ghr-pypi](https://pypi.org/project/ghr-pypi/) does the same for Python packages: a
  PyPI index for wheels in GitHub releases.
- [Reprox](https://github.com/leoherzog/reprox) builds APT and RPM indices from GitHub
  releases on request, as a Cloudflare Worker.
