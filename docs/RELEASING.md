# Releasing Mica

The version is typed once, in `shard.yml`. Everything else that shows it is
listed in [`scripts/version_references.yml`](../scripts/version_references.yml).

1. Run the macOS workflow manually on the release commit
   (`gh workflow run ci.yml -R amberframework/mica --ref <release branch or commit's branch>`, or
   Actions > CI > Run workflow) and wait for every macOS job to pass before
   tagging. Pull requests and default-branch pushes skip macOS until our own
   macOS test VMs take over.
2. Set `version:` in `shard.yml`.
3. In `CHANGELOG.md`, turn `## Unreleased` into `## <version> (<date>)`.
4. Run `ruby scripts/version_references.rb write` on a Mac with the Xcode
   command line tools. It updates `Mica::VERSION`, the README and the bug
   form, redraws the version badge, and ends with the check that CI runs.
5. Open the release pull request. Tag the merge commit `v<version>` once CI
   is green, and publish the GitHub release with the commit hash, the tarball
   and its sha256.

CI runs `ruby scripts/version_references.rb check` on every pull request.
When it reports a version typed by hand, add the text to `references` if it
means "the current release". If the version belongs to another project or
records a past release, add its sentence to `allowed_text`. The check reads
files that git tracks, so `git add` a new page first.
