# Releases and release notes

For a product: a repo whose versions someone installs (an npm package, an image others pull, a GitHub Action, a Mac app).
A service has no version; its live sha is one.

## Deploy and release are two things

A merge deploys, always. A release gives a version to the people who install the product, and nothing in production waits
for it. A self-updating app releases on ship when its product paths changed (shutterflow `scripts/release-on-ship.sh`). A
package, image or action that others pin is cut by `make release` or its workflow, and a major is the owner's call.

## Notes are written with the change

Copy these from rollhook (`master`): `scripts/check-fragment.sh` (the gate) with its test `scripts/check-fragment.test.sh`, `scripts/release-notes.mjs` (the notes step), `.changie.yaml` and `.releaserc.json`.

A commit subject says what was done to the code. A release note says what changed for the person using the product. So no
release text is derived from commit subjects, and the one who knows the effect writes it: the lead, in the same commit.

`bunx changie new --kind <Added|Changed|Fixed|Removed|Security> --body "<one sentence>" --interactive=false`

It writes `.changes/unreleased/<Kind>-<time>.yaml`. One file per change, so parallel leads never conflict on a shared notes
file. `changie` is pinned per repo, and the gate, a lead's shell and the notes step all run that pin, never a brew install (`release-reference.md` §Pinning changie).

The sentence is for a user of the product, in present tense, without file names, Issue numbers or internal names:

- Fixed: "The update dialog shows what changed in the new version."
- Added: "`deploy --wait` returns only after the new container is healthy."
- Changed: "Rooms keep their vote history for 30 days instead of 7."
- Removed: "The `--legacy-auth` flag is gone; use a token."

No fragment for a refactor, a test, CI, internal docs or a dependency bump without a change in behaviour. No fragment
either for the fix of a bug that never shipped: a release note describes the difference between two releases, not the way
there.

Such a commit says so with the trailer `Changelog: none`, and the gate exits 0 for it. A `feat` commit bumps the minor version whatever its effect, so infrastructure with no user-visible change is `chore` or `ci`.

The gate (`scripts/check-fragment.sh`) fails a branch whose `feat` or `fix` commits change the product paths it lists and that adds no fragment; the message names the command above. It runs in the repo's local check: `make check`, or `make check-fast` where `checks:` tiers exist (`SKILL.md`). CI has no base branch to compare, so the release refusal in §Cutting a release backstops it. The added-fragment diff uses `--no-renames`: a pruned fragment and a similar new one are not a rename.

The parse check needs no base ref, so it is a line in `make check` itself, not in the gate script: `<pinned changie> batch 999.0.0 --dry-run >/dev/null` (rollhook's `check-fragment` target). It fails a fragment that does not parse, such as an unquoted `: ` in its body (`mapping values are not allowed`), on the branch that added it, not at the next release.
## A release someone wants to read

A reader decides in the first two lines whether a release matters to them. So a minor or major release opens with a lead:
one to three sentences on what the release is about for its user, written by whoever cuts it, from the fragments and
nothing else, under a title. A patch has neither, and nor has an app's unattended release. The lead is `.changes/unreleased/lead.md`. The notes step passes `--header-path lead.md`, relative to the unreleased directory (a path with `.changes/` prints nothing), and `afterVersion: 0` puts the lead right under its heading:

```
## 1.23.0 - 2026-12-04 — Deploys wait for a healthy container
Deploys now wait for the new container to be healthy, and a failed one says which check failed.

### Added
* `deploy --wait` returns only after the new container is healthy.
### Fixed
* A failed deploy names the health check that failed instead of "timeout".
```

The heading is `versionFormat` in `.changie.yaml`: a repo with `## [v1.2.3](compare) (date)` headings keeps them through `{{.PreviousVersion}}`, so a page that parses the file carries on.

The title is the first line of `lead.md`, `# <title>`: a few words a user would repeat. The notes step moves it onto the
heading after the date, and `releaseNameTemplate` in `.releaserc.json` names the GitHub release from that heading
(`v1.23.0 — …`), as basalt-ui `scripts/release-plugin.ts` does.

The lead names the one or two changes most users will meet, in the product's own words, without "this release" boilerplate,
version numbers or thanks; a major's title and lead celebrate what the user can now build, not the stack under it. Within a
kind, the change most users meet comes first. Run a lead through `/prose`.

## Cutting a release

Steps 2 and 6 are for a release that commits back; see `release-reference.md` §An unattended release.

1. **One version source.** The version stays with the repo's tool: semantic-release from the commits, or the build script's
   count for an app. Changie computes none where another tool does.
2. The notes step (`scripts/release-notes.mjs`) batches the fragments into `.changes/<version>.md` and rebuilds `CHANGELOG.md` in `prepare`. `generateNotes` runs twice in a real run, so it reads `.changes/<version>.md` when that exists. A dry run prints the notes and deletes nothing, because `prepare` is skipped. In a release-it repo, `--dry-run` also skips its `github.releaseNotes` command and its hooks, so the release workflow previews the notes in a step of its own. `.releaserc.json` commits `.changes` with `CHANGELOG.md`, so the consumed fragments land in the release commit as deletions.
3. `.changes/<version>.md` is the one text for every surface, so the surfaces cannot drift:

| Surface | How |
|-|-|
| GitHub Release | `gh release create --notes-file`, or a semantic-release `generateNotes` step that prints the file (basalt-ui `scripts/release-plugin.ts`) |
| `CHANGELOG.md` | `changie merge`; never edited by hand |
| Sparkle update dialog | embedded in the appcast item: `generate_appcast --embed-release-notes` with the notes beside the archive (iris `scripts/mac-release.sh`) |
| Tauri updater | the manifest's `notes` field (shutterflow `scripts/update-manifest.sh`) |
| A site's "what's new" page | reads `CHANGELOG.md` at build |

4. **A release without fragments.** An app that updates itself may release without one (the build still carries fixes);
   its notes are the one line "Maintenance release." A package, image or action does not release without one: the notes step refuses a real release with no fragment, since `changie batch` alone exits 0 with an empty file. Two exceptions: a major may stand on `lead.md` alone when its past commits have no fragments, a rebuild the owner ruled on (free-planning-poker's 9.0.0); and a patch is refused while `lead.md` is pending, because `changie batch` would spend the lead on it. So a release with commits since the last tag and no fragment is not cut; the merges still deploy.
5. **A major or a first release** has a longer lead: what the version is and how to move to it. basalt-ui's
   `releases/next.md` and its `release-notes` skill are the pattern.
6. The release commit carries `[skip ci]`, unless a workflow builds from `CHANGELOG.md` on push (a site's "what's new" page): that push is what publishes the release there, and `[skip ci]` leaves the page stale until the next site change. A product tag is `v<semver>`; an app in a repo with other parts is
   `<app>-v<version>-<build>`.

## Unattended and existing repos

Read `release-reference.md` beside this file for an unattended app's release (§An unattended release) and for adopting this flow in a repo that already has releases (§Adopting it in a repo that has releases).
