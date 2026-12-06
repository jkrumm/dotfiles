# Plan: the kinds

Reference for [SKILL.md](../SKILL.md) step 1. **The sitting derives the kind and never asks it:** from `project.yaml`, the
packet (`factory plan context --repo <r>`) and the class table of the `repo-standards` skill ("The class decides"),
which defines the classes. A repo can be two kinds. The kind sets what the dossier adds, which checks the rows name,
which questions are his, and which traps to look for.

| Kind | How you know | Dossier adds | Checks rows name | Questions that dominate | Traps |
|-|-|-|-|-|-|
| **Product** | deploy targets with users; telemetry | users and numbers, analytics, DESIGN.md, the look's references | e2e or ui-test by name, `make verify` on the target | destination, looks (exhibits), cuts | worth: is this the best next thing; looks decided after ship |
| **Library** | a published package with consumers | consumers and their pins, open asks from consumers, release lag, CI red rate | the library's CI suites by name, the pack test, a consumer check | a public break, a major, the release window | rows bundle four to six features and go red on CI; opus planned in |
| **Service or infra** | `deploy.mode: make` to a host, no published package | host facts, secrets refs, `make doctor`, restart blast radius | `make check`, `make verify` on the host | hands (logins, a host step), downtime for others | an Errand discovered mid-chain |
| **Brain or config** | `deploy.mode: none`, a vault or dotfiles-private | vault lint, write classes, who else writes there | vault-lint, the repo's lint | authority, retention, privacy | rows filed in the wrong repo; memos that pollute the vault |
| **Factory** | software-factory, agent-workflows | the lens memos, `docs/plan.yaml` rows open, the core freeze | `make check-fast`, named unit tests, `make e2e E2E_FILES=...` | none of the core's shape is his unless it changes what reaches him | changing filing or admission while he is away |
| **Work repo** | no `project.yaml` or `work: true` | his words only | the repo's own gate | all of it: colleagues | names of the repo outside it |
