# Releasing Mica

The version is typed once, in `shard.yml`. Everything else that shows it is
listed in [`scripts/version_references.yml`](../scripts/version_references.yml).

1. Set `version:` in `shard.yml`.
2. In `CHANGELOG.md`, turn `## Unreleased` into `## <version> (<date>)`.
3. Run `ruby scripts/version_references.rb write` on a Mac with the Xcode
   command line tools. It updates `Mica::VERSION`, the README and the bug
   form, redraws the version badge, and ends with the check that CI runs.
4. Open the release pull request. Tag the merge commit `v<version>` once CI
   is green, and publish the GitHub release with the commit hash, the tarball
   and its sha256.

CI runs `ruby scripts/version_references.rb check` on every pull request.
When it reports a version that is not declared, add the text to `references`
if it means "the current release", or to `history_text` if it records what
happened in that release.
