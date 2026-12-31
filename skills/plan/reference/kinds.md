# Plan: the kinds

Reference for [SKILL.md](../SKILL.md) step 1. **The sitting derives the kind and never asks it:** from `project.yaml`, the
packet (`factory plan context --repo <r>`) and the class table of the `repo-standards` skill ("The class decides"),
which defines the classes. A repo can be two kinds. Four kinds are read from the ask, not from the repo: the three text kinds (article, page that sells, identity) and App window; a row can be a repo kind and one of them. The kind sets what the dossier adds, which checks the rows name,
which questions are his, and which traps to look for.

| Kind | How you know | Dossier adds | Checks rows name | Questions that dominate | Traps |
|-|-|-|-|-|-|
| **Product** | deploy targets with users; telemetry | users and numbers, analytics, DESIGN.md, the look's references | e2e or ui-test by name, `make verify` on the target | destination, looks (exhibits), cuts | worth: is this the best next thing |
| **Library** | a published package with consumers | consumers and their pins, open asks from consumers, release lag, CI red rate | the library's CI suites by name, the pack test, a consumer check | a public break, a major, the release window | rows bundle four to six features and go red on CI; opus planned in |
| **Service or infra** | `deploy.mode: make` to a host, no published package | host facts, secrets refs, `make doctor`, restart blast radius | `make check`, `make verify` on the host | hands (logins, a host step), downtime for others | an Errand discovered mid-chain |
| **Brain or config** | `deploy.mode: none`, a vault or dotfiles-private | vault lint, write classes, who else writes there | vault-lint, the repo's lint | authority, retention, privacy | rows filed in the wrong repo; memos that pollute the vault |
| **Factory** | software-factory, agent-workflows | the lens memos, `docs/plan/` rows open, the core freeze | `make check-fast`, named unit tests, `make e2e E2E_FILES=...` | none of the core's shape is his unless it changes what reaches him | changing filing or admission while he is away |
| **Work repo** | no `project.yaml` or `work: true` | his words only | the repo's own gate | all of it: colleagues | names of the repo outside it |
| **Article** | the ask is a post, a launch post or an article under his name | his dictation first, about ten minutes of voice kept verbatim, and the article row of `brain/voice.md` | the prose skill's gate, no `[NEED` left, each figure renders | his points, answered back numbered in his words before anything is built | an invented incident, number or quote; a title that asks a question |
| **Page that sells** | a landing page, a launch page, a product's first screen | the product's shelf row (shots at 1440 and 390), his words verbatim (drafted from the record for him to correct), DESIGN.md Identity, the product's verdicts and `brain/wiki/basalt-ui/taste.md` (what he repeats on every page) | the site-copy lint, shots at 1440 and 390 in both schemes, every claim listed beside the line it comes from | references proposed as a default he confirms, one of three whole pages (every section finished, an identity carried through), up to five tours; every tour's link is the page's marks door (the step below) | a row that asks the lead to choose a look; word counts treated as refusals; first screens or concepts shown as the design (he reads them as too little effort) |
| **Identity** | the ask is a mark, a typeface or a name | his picks on the numbered sheet of references, and the angle check's four fields: instead of, their words, taken, checked | a lab route with a switcher per axis | the mark, one display face, a signature object or texture, a background | a rule written from one note |
| **App window** | the ask changes a window, a popover or a menu of a native app | current pictures of the surface (the CI artifact, else the app's snapshot harness), the repo's docs/design/verdicts.md if there is one, rules/apple-ui.md once it exists | the harness entry by name, in light, dark and at the smallest width; the lead's fast check, never the app build of the full gate | two or three variants, drawn in the product's own toolkit on a throwaway branch (a Mac app: a small SwiftUI script that writes PNGs, light and dark, one chosen row), never as an HTML sketch; the brief names keys, focus and states before anyone draws | a row that asks the lead to choose a look; a still picture as proof for motion or focus; an HTML sketch of the window |

## Before each tour of a page

He never saw the marks toolbar in the first sitting because he was given the deployed address, where it does not load.

1. The product's main checkout holds what he should see: the round is merged and pulled.
2. `factory mark hold` takes the repo's marks for this sitting (`--help` for its flags).
3. His link is the dev door `https://<door>.<dev domain>/<path>`, the door from `config/mini/services.yaml` whose service has a `start` command; it wakes on his first request. The deployed address goes beside it, for his phone.
4. One line tells him what to do: mark on the page with the toolbar and press Send, or talk it through.
5. After the tour, `factory mark list --repo <project>` is read beside his words, and each note of either kind becomes a verdict row. A note in three rows goes to `taste.md`; one about wording goes where `brain/voice.md` sends word verdicts, and the new text through the prose skill.
