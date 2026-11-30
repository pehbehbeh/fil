# Releases come from Conventional Commits

release-please builds the changelog and the next version from the commits on `main`, opens a release PR with them, and
publishing to Hex runs in CI once that PR is merged. Pull requests are squashed, so each one is a single commit whose
message is its title, a Conventional Commit, and that title is the changelog entry. The changelog has release-please's
own format from 0.4.0 on, and the sections up to 0.3.0 keep their Keep a Changelog format. The docs examples ask for
`{:fil, "~> 0.3.0"}` instead of `{:fil, "~> 0.3"}`, because release-please can only replace a whole version.

## Considered options

- Keeping `bin/release` and the hand-written entries under `## [Unreleased]`. Each entry was a paragraph with every
  option and edge case of the change, but writing and checking them was manual work in every pull request, and the
  release ran on one machine with a Hex key.
- release-please with merge commits. It reads every commit of a merged branch, so `test:` and `fix: typo` commits end up
  in the changelog, and the merge commit repeats the PR title next to them.
- release-please without its changelog (`skip-changelog`), which leaves the rolling of `## [Unreleased]` and the release
  notes to a script again.
- Keep a Changelog headings (`feat` as Added, `fix` as Fixed). `Changed` and `Removed` have no commit type, so those
  changes would land under Added or in the breaking changes anyway.

## Consequences

- `git log --first-parent main` no longer shows the commits of a branch, only one squashed commit per pull request.
- A changelog entry is one line, the PR title. Details of a change are in the pull request, which the entry links.
- A PR title that isn't a Conventional Commit would drop the change from the changelog, so `pr-title.yml` checks it.
- `~> 0.3.0` allows only patch versions of 0.3, where `~> 0.3` allowed everything below 1.0. Before 1.0 a minor version
  may break the API, so the examples are stricter in the way users want anyway.
