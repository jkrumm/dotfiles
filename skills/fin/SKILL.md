---
name: fin
description: "Finance and tax data through `argo finance`: documents, transactions, tax sheets, investments and market data. Use for money, Steuererklärung, ELSTER, Finanzamt, accounts, Depot, receipts, Belege, donations and business costs (EÜR), or filing documents into the vault or HomeLab share."
---

# fin — the finance vault

The finance service on the mini holds the accounts, bookings, documents, tax records and depot; `argo finance` is the way in (on the MacBook: `ssh mini 'argo finance <operation>'`, file paths then on the mini). The service does the deterministic work (PDF text, OCR, hashing, backups); you do judgment. The operations, live:

!`argo finance --help 2>/dev/null | awk '/^  [a-z]/{printf "%s ", $1; n++} END{if (!n) print "argo is not on this machine: on the MacBook run ssh mini argo finance --help"}'`

Read `argo finance <operation> --help` before a flag or a body (`--body '<json>'`). Answers are JSON. A write needs a write-scoped token and changes real data.

## Recipes

```sh
# Health, counts, latest bookings; then balances, categories and depot value
argo finance status
argo finance summary

# Documents for a tax year, one document's text, its bytes
argo finance doc-list --year 2025
argo finance doc-text --id <id>
argo finance doc-get --id <id> --out "$(mktemp -d)/document.pdf"

# Bookings: filtered list, counterparties
argo finance tx-list --since 2025-01-01 --until 2025-12-31 --search <words>
argo finance tx-counterparties

# One read-only SQL statement
argo finance sql --body '{"query": "SELECT substr(id,1,12) id, filename, kind FROM documents WHERE text LIKE \u0027%Zuwendungsbestätigung%\u0027"}'

# Tax: EÜR, what differs before filing, the sheet as Markdown
argo finance tax-euer --year 2025
argo finance tax-check --year 2025
argo finance tax-sheet --year 2025 --out <file>
```

`tax-check` answers `ok: false` with what differs; `tax-sheet-record` stores the sheet, the baseline of the next change list. Market and ETF reads (`market-*`, `etf-*`) are public data.

## ING

The service syncs ING on its own (`argo finance sync` starts one now, `sync-runs` says how it ended). The read of orders, plans and Post-Box documents is MacBook-only and started by the owner, never by an agent: `bun ~/SourceRoot/argo/apps/finances/scripts/ing-read.ts` there, or the "Start the read" button on Argo's /finance page, which starts the same read; either needs an approval in the ING app. `argo finance depot-ing-read` says whether one is due.

## Documents and filing

Document kinds include `finanzamt-schreiben`, `steuerbescheid`, `lohnsteuerbescheinigung`, `gehaltsabrechnung`, `kontoauszug`, `depot`, `rechnung`, `spende`, `gewerbeanmeldung`, `vollmacht`, `finanzierung`, `vertrag` and `other`. Reuse a fitting kind; add a new one only when none fits, and say so.

Find a filed scan or mail document with `argo docs find` and read it with `argo docs text` (skill documents); scans and mail attachments are filed by the paper pipeline, never by hand here. For a file handed over directly:

1. Add it: `argo finance doc-add --file <path> --kind <k> --year <yyyy> --issuer <i>` (a known file is deduplicated by hash).
2. Copy it to the HomeLab `Dokumente` share: `Steuer/<year>/` for tax, `Firma/<year>/` for business costs, or `Finanzen/<Bank>/<year>/` for statements (year of the period covered). Name it `<YYYY-MM-DD> <Issuer> <What>.<ext>` using the document date.
3. Never delete the original before both steps succeed.

If the share is not mounted, tell the owner; do not work around it.

## Hard rules

- No personal data in this public repo, including code, tests, docs or commit messages.
- Document and sheet files only into a `mktemp -d` directory; delete it when done.
- Not tax advice: state facts with sources and identify judgment calls and their evidence as risks.
- For browser work the owner logs in and presses every final submit.
