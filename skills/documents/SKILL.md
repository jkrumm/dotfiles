---
name: documents
allowed-tools: Bash(paper --help *), Bash(argo docs --help *)
description: "Paper documents end to end through the `paper` and `argo docs` CLIs: scan with the owner at the Brother scanner, the Eingang/Scans inbox and its review items (decide one), find a filed document by issuer, kind, date or words, print a file or a filed document (one- or two-sided, landscape, envelopes, labels, toner, cancel). Use when the user mentions scanning, a scanned paper, the inbox, a document in review, where a paper is filed, finding a document, or printing."
---

# Documents: paper in, filed, findable, printed

Two CLIs: `paper` drives the hardware (scan, print), `argo docs` reads and decides what is filed and waiting. `argo` runs on the mini (the MacBook has none: `ssh mini 'argo docs <name>'`). `paper` prints one JSON line per call (exit 0 `ok: true`, 1 a refusal with `message`, 2 usage); `argo` prints the route's answer and exits 1 on a refusal. Hardware verbs, live (descriptions cut at a column; `paper <verb> --help` has the flags, `paper doctor` is the health check):

!`paper --help 2>/dev/null | awk '/^  (scan|print|doctor)/{print substr($0,1,110); n++} END{if (!n) print "paper is not on this machine"}'`

Filed documents and the inbox, live (`argo docs <name> --help` has the flags):

!`argo docs --help 2>/dev/null || echo "argo is not on this machine: on the MacBook run ssh mini argo docs --help"`

## Who owns which step

| Step | Where | Owner |
|-|-|-|
| Scan: pages wait as a *pending scan* until Submit | state on the mini, once | `paper scan` |
| Inbox: `Dokumente/Eingang/Scans/`, `scan-<date>-<time>.pdf`, pairs `-vorne` / `-hinten` | the Dokumente share | the pipeline |
| Pipeline every 5 min: collate, turn, OCR, split, classify, file; unclear files go to `review/` with a `.why.txt` | mini | the paper repo's inbox page |
| Decide and correct: `argo docs inbox`, `argo docs file`, `argo docs fix` | over Argo | a person asked |
| Index: one note per document, `Areas/Documents/<year>/<name>.md` in the brain | brain | the pipeline writes, `argo docs find` reads |
| Print: the CUPS queue of the same device | each Mac has its own | `paper print` |

On the MacBook `paper scan` runs on the mini (`host` in `~/.config/paper/config.json`), so `paper scan status` gives the same answer on both Macs. If the mini does not answer, the call fails with one JSON line naming it; it never scans locally. `paper print` always runs on the machine you type it on.

## Scan, with the owner at the scanner

1. `paper scan check`: scanner reachable and idle, paper in the feeder, nothing pending that refuses it. Read-only.
2. Start only when the owner says the stack is in: `paper scan start --mode feeder` (also `fronts`, `backs`, `flatbed`, `more`; `--wait` blocks for the result).
3. `paper scan status` shows progress, `lastResult` and `actions`, the allowed next steps each with its command.
4. Count the pages against the sheets, then `paper scan submit`. The scanner reports a feeder that stopped mid-stack as a clean success, so the count is the only check; `more` appends the rest. `paper scan discard` drops the pending scan.

Nothing reaches the inbox without Submit. A symptom list is in `paper scan log` (every page, the device's final job record).

## Decide a review item

`argo docs inbox` shows each review file of the scans and of the mail attachments (`source` scan|mail, `ageSeconds`) with its `reason`, the pipeline's `proposal` (kind, date, a `split` with its `starts`) and the `sides` of a collated pair.
Decide with `argo docs file --name <review-file>` plus `--single`, `--split 9,10,12`, or the values `--kind`, `--issuer`, `--date`, `--title`, `--object`; the move carries the decision and the pipeline files it on its next run. Values describe one document and are refused with `--split`. A mail attachment (`source: mail`) has no name contract: it is filed at once (it runs the pipeline and can take minutes; no `--split`). A filed document that is wrong is corrected with `argo docs fix --id <id>` and the values, never by renaming on the share: the brain note and the text file carry its path.

While `Eingang/Scans/.fin-inbox.lock` exists a run is filing: do not move, rename or delete inbox files, and never write into `done/`.

## Find a document

`argo docs find` filters by `--kind`, `--issuer`, `--year`, `--taxYear`, `--tag` or `--query` words, newest first. `argo docs read --id <id>` is one record, `argo docs text --id <id>` answers its extracted text itself, and `argo docs pdf --id <id> > <file>` writes the original (into a `mktemp -d` directory; delete it when done).
After a filing, nothing shows for up to 5 minutes (the pipeline interval) and a pair waits 30 s after its last write; a lone `-vorne` waits 30 minutes for its `-hinten`.

## Print

- `paper print check` first: state, toner (`tonerPercent`, `tonerLow`), queued jobs. `paper print capabilities` says which flags the queue accepts.
- `paper print <file>` or `paper print --doc <id>` for a filed document. Two-sided long edge for every document, landscape or not; one-sided when the job fits one sheet side. `--short-edge` only for a landscape-only deck that should flip like a book; the reply says which edge and why. `--simplex` only when asked, `--pages 1-3`, `--copies N`, `--n-up N`.
- Envelopes and labels: `--media EnvDL|EnvC5|Env10` or `--media-type envelope|labels`; both imply the manual tray and one-sided, and the owner loads the tray first.
- `paper print status [<jobId>]` follows a job; `paper print cancel <jobId>` stops it. A file named `check`, `status`, `capabilities` or `cancel` needs `./` in front.

## Never

- **Start a scan from an unattended script, a test or a hook.** It needs paper in the feeder and a person at the machine. Reading state is always fine.
- **Print as a proof.** Prove with `paper print <file> --dry-run`, `paper print check`, or `--hold` then `paper print cancel <jobId>`. No `lp` or `cancel` by hand.
- **Paste document contents anywhere.** No text, issuer or name of a filed document in another repo, an Issue, a commit, a log or a web request.
- **Rename, move or edit inbox files by hand.** A review file is decided with `argo docs file`; it and `argo docs fix` change real documents, so only when a person asked, never in a test.
- **Copy an original onto the Dokumente share by hand.** A new paper goes into the inbox. A file that belongs in a folder of its own on the share is indexed at once with `paper-core docs adopt <share-path>` (`paper-core docs adopt --help`); a folder of copies to be sent gets a `.paper-package` file.

Why a step is built the way it is: `~/SourceRoot/argo/apps/paper/AGENTS.md`, `docs/scanner.md`, `docs/printer.md`; the pipeline: `~/SourceRoot/argo/apps/paper/docs/inbox.md`.
