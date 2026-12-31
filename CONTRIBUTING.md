# Contributing

Contributions are welcome through GitHub pull requests.

These guidelines apply to everyone, whether a change is written by hand or with
the help of AI tools. AI agents read the same rules through [AGENTS.md](AGENTS.md).

## Before You Start

Small fixes and documentation improvements can go directly to a pull request.
Before starting a large feature, breaking change, or substantial refactoring,
[open an issue](https://github.com/jkroepke/release-pkg-index/issues/new/choose)
to discuss the proposal with the maintainer.

Read the [Readme](README.md), in particular
[How it works](README.md#how-it-works), for an overview of the action and the
layout of the Pages site it publishes.

## Project Rules

- The action is a composite action for Ubuntu runners, written in Bash and in Python 3
  with the standard library only. It installs what the runner lacks from the Ubuntu
  archive in its "Install tools" step, and from nowhere else. Never add a dependency
  that needs Node.js or pip; the Node.js files in the repository root only cut
  releases.
- The packages stay in GitHub Releases. The action only publishes signed indices
  that point to the release assets.
- Users install the `.sources`, `.repo` and apk key files once. A change must keep
  installed repositories working; the
  [smoke tests](scripts/smoke-test.sh) install from the new indices on every
  distribution the workflow lists.
- Files whose name carries their contents, such as `by-hash/` and `snapshots/`,
  are written once and never changed.

## Required Checks

Before committing a change, run the linters on the files you changed, and the unit tests:

```shell
shellcheck scripts/*.sh test/*.sh
shfmt --diff --indent 2 scripts/*.sh test/*.sh
ruff check --config .github/linters/.ruff.toml scripts test
codespell
python3 -m unittest discover --start-directory test
```

Each script in [`scripts`](scripts) also runs outside of Actions; see the comment at
the top of each. [`ci.yaml`](.github/workflows/ci.yaml) runs
[super-linter](https://github.com/super-linter/super-linter), runs the action
against real releases of other repositories, installs the packages in containers,
and runs [`test/incremental.sh`](test/incremental.sh),
which builds one site again and again as the runs after the first one do. The job that
publishes to a throwaway branch needs a write token, so it runs on `main` and by hand
(Actions, ci, Run workflow, on your branch), not on pull requests: a maintainer starts
it for a change to [`scripts/publish.py`](scripts/publish.py) or the publish step. On pull
requests it also shows the release that the squash merge would cut. The `fail` job of
that workflow fails when any job that should run did not succeed, and is skipped otherwise.
The branch ruleset requires it, the DCO check, and the title and label checks of
[`pr-check.yaml`](.github/workflows/pr-check.yaml).

If a check cannot run because of missing dependencies or network restrictions,
state that limitation in the pull request's testing notes.

## Submit a Pull Request

1. Fork the repository and create a branch for your change.
2. Keep the change focused, and update tests and documentation when needed.
3. Sign off each commit with `git commit -s` to certify the
   [Developer Certificate of Origin](https://developercertificate.org/).
4. Open a pull request and explain the change, its reason, and how you tested
   it. Cite relevant files or lines and include the required check results.

### Pull Request Conventions

- **Title**: Pull requests are squash merged, and
  [semantic-release](https://github.com/semantic-release/semantic-release) cuts the
  next release from the squash commit, so the title follows
  [Conventional Commits](https://www.conventionalcommits.org). Start it with `feat:`
  for a new feature, `fix:` for a bugfix, `docs:` or `chore:`, as required by CI.
  Use the `!` form, such as `feat!:`, for a breaking change, together with the
  `💥 breaking-change` label; a `BREAKING CHANGE:` line in the description is not
  read. `feat` and `fix` cut a release, `docs` and `chore` don't. Write the rest as a concise description of the
  user-visible change: GitHub publishes the titles in the release notes.
- **Labels**: Every pull request needs one of the labels `💥 breaking-change`,
  `✨ enhancement`, `🐞 bug`, `📖 docs`, `🛠️ dependencies` or `chore`. The release
  notes group the pull requests by these labels, and leave out `chore`.
- **Review feedback**: Add new commits when addressing review feedback instead of
  rewriting your history.

## Releases

After the tests pass on `main`, semantic-release tags the next version, the
workflow creates the GitHub release with generated notes and moves the major tag,
for example `v1`, to it. Releases are immutable.

## Documentation

Documentation lives in the [Readme](README.md). Inputs and outputs of the action
are documented in [`action.yml`](action.yml) and in the tables of the readme; keep both in
sync.

Documentation must follow the
[textlint terminology rules](https://github.com/sapegin/textlint-rule-terminology/blob/master/terms.jsonc).

## AI Guidance

Using AI tools to help write your PR is acceptable, but as the author, you are responsible for understanding every change. If you used AI tools in preparing your PR, you must disclose this in the description of your PR. For example, including "This PR was written in part with the assistance of generative AI," in the PR description is sufficient.

Listing AI tooling as a co-author, co-signing commits using an AI tool, or using the assisted-by, co-developed or similar commit trailer is not allowed.

The commit message or the PR description is the primary way in which you communicate the intention of a pull request to maintainers and other contributors.

Please do not use AI to generate the commit message, as it can often turn into an unnecessary wall of text, with code-level details about the change, without capturing original motivations for it. If such a description is raised, it will be ignored for review until rectified.

Do not leave the first review of AI generated changes to the reviewers. Verify the changes (code review, testing, etc.) before submitting your PR. Reviewers may ask questions about your AI-assisted code, and if you cannot explain why a change was made, the PR will be closed.

When responding to review comments, you must do so without relying on AI tools. Reviewers want to engage directly with you, not with generated responses. If you do not engage directly with reviewers, the PR will be closed.

## Community Requirements

This project is released with a [Contributor Covenant](https://www.contributor-covenant.org).
By participating in this project you agree to abide by its terms.
See [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

Report security issues as described in [SECURITY.md](SECURITY.md), never in a public issue.
