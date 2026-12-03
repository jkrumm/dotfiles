# Release reference

Read this when a product is released unattended, or when a repo that already has releases adopts this flow. `release.md` beside this file has the rest.

## Pinning changie

A JS repo pins the npm package as an exact dev dependency with no postinstall script: `bunx changie` runs it in a shell, and the notes step runs `node_modules/.bin/changie`. An unattended job runs `node_modules/changie/npm/changie.js` with bun (§An unattended release). A repo with no `package.json` pins the release binary by version and SHA-256 in its pinned-tool script (ntfy-mac: `scripts/tools.sh`, which fetches it and checks the hash), and the gate's message, the notes step and a lead's shell all run that path instead of `bunx changie`.

## An unattended release

An unattended app commits nothing back: a detached release's commit would race the merge window and move the commit count. shutterflow's answer (`docs/engineering/deploy.md` §Release notes; iris's `scripts/release-notes.ts` is the Mac twin):

- **Which sentences:** the fragments added since the newest published release's `target_commitish`, asked from GitHub. Nothing published means all; none added means `Maintenance release.`
- **Nothing consumed:** no `changie batch` in the tree, no `.changes/<version>.md`, no `CHANGELOG.md`, no `[skip ci]` commit (a `[skip ci]` head has no check run). A failed or rolled-back release loses no sentence.
- **Released fragments stay** in `.changes/unreleased/`; pruning is optional (only added files count).
- **Batch in a scratch copy** holding `.changie.yaml` and only those fragments: `bun node_modules/changie/npm/changie.js batch <version> --dry-run`. Not the `.bin` shim (`#!/usr/bin/env node`).
- **Plain text:** `.changie.yaml` has `versionFormat: ''`, `kindFormat: '{{.Kind}}'` and `changeFormat: '- {{.Body}}'`: no headings.
- **A failed base lookup stops the release.**

For multiple package version lines, basalt-server's `scripts/release-notes.ts` batches in a scratch directory containing only the package's fragments and lead since its last tag; it commits nothing back. The lead is `.changes/unreleased/<package>.lead.md`; its optional first line `# <title>` names the release.

## The GitHub release step

Configure `@semantic-release/github` with `"successComment": false` and `"releasedLabels": false`. Its success step looks up
the pull request of every released commit to comment on and label it: on basalt-ui 3.0.0 (2,815 commits) that held the
release run for over 25 minutes after npm already served the version, and on a repo with one owner the comments carry nothing.

## Adopting it in a repo that has releases

Keep the existing `CHANGELOG.md` entries by splitting them into `.changes/<version>.md`, one file per version, text verbatim. Not the header template and not one legacy file: the header sits above the new entries, and a footer is per version. Rollhook's 39 files (`.changes/1.0.0.md` to `1.22.0.md`) reproduce its `CHANGELOG.md` through `changie merge` (`diff -B` identical). Add the fragment line to the repo's `AGENTS.md`
where it tells a lead how to ship, since that is the line a lead reads on every Issue.
