# Releases and release notes

For a product: a repo whose versions someone installs (an npm package, an image others pull, a GitHub Action, a Mac app).
A service has no version; its live sha is one.

## Deploy and release are two things

A merge deploys, always. A release gives a version to the people who install the product, and nothing in production waits
for it. A self-updating app releases on ship when its product paths changed (shutterflow `scripts/release-on-ship.sh`). A
package, image or action that others pin is cut by `make release` or its workflow, and a major is the owner's call.

## Notes are written with the change

A commit subject says what was done to the code. A release note says what changed for the person using the product. So no
release text is derived from commit subjects, and the one who knows the effect writes it: the lead, in the same commit.

`changie new --kind <Added|Changed|Fixed|Removed|Security> --body "<one sentence>" --interactive=false`

It writes `.changes/unreleased/<Kind>-<time>.yaml`. One file per change, so parallel leads never conflict on a shared notes
file. `changie` is one binary for every language (`brew install changie`, or the npm package `changie` as a dev dependency).

The sentence is for a user of the product, in present tense, without file names, Issue numbers or internal names:

- Fixed: "The update dialog shows what changed in the new version."
- Added: "`deploy --wait` returns only after the new container is healthy."
- Changed: "Rooms keep their vote history for 30 days instead of 7."
- Removed: "The `--legacy-auth` flag is gone; use a token."

No fragment for a refactor, a test, CI, internal docs or a dependency bump without a change in behaviour. No fragment
either for the fix of a bug that never shipped: a release note describes the difference between two releases, not the way
there.

The gate lives in the repo's `make check-fast`: a branch with a `feat` or `fix` commit under the product's paths and no new
file in `.changes/unreleased/` fails, and names the command above.

## Cutting a release

1. **One version source.** The version stays with the repo's tool: semantic-release from the commits, or the build script's
   count for an app. Changie computes none where another tool does.
2. `changie batch <version>` writes `.changes/<version>.md` and deletes the fragments; `changie merge` rebuilds
   `CHANGELOG.md`. `--dry-run` on both for a dry release, because a real `batch` deletes the fragments.
3. `.changes/<version>.md` is the one text for every surface, so the surfaces cannot drift:

| Surface | How |
|-|-|
| GitHub Release | `gh release create --notes-file`, or a semantic-release `generateNotes` step that prints the file (basalt-ui `scripts/release-plugin.ts`) |
| `CHANGELOG.md` | `changie merge`; never edited by hand |
| Sparkle update dialog | embedded in the appcast item: `generate_appcast --embed-release-notes` with the notes beside the archive (iris `scripts/mac-release.sh`) |
| Tauri updater | the manifest's `notes` field (shutterflow `scripts/update-manifest.sh`) |
| A site's "what's new" page | reads `CHANGELOG.md` at build |

4. **A release without fragments.** An app that updates itself may release without one (the build still carries fixes);
   its notes are the one line "Maintenance release." A package, image or action does not release without one.
5. **A major or a first release** opens with a paragraph written for it, above the fragments: what the version is and how
   to move to it. basalt-ui's `releases/next.md` and its `release-notes` skill are the pattern; run the paragraph through
   `/prose`.
6. The release commit carries `[skip ci]`. A product tag is `v<semver>`; an app in a repo with other parts is
   `<app>-v<version>-<build>`.

## Adopting it in a repo that has releases

Keep the existing `CHANGELOG.md` entries below the new ones (`changie merge` rewrites the file from `.changes/*.md`, so move
the old text into the header template or one legacy version file first). Add the fragment line to the repo's `AGENTS.md`
where it tells a lead how to ship, since that is the line a lead reads on every Issue.
