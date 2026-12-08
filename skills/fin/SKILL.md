---
name: fin
description: "Finance and tax vault through the fin CLI: documents, transactions, tax sheets, investments and market data. Use for money, Steuererklärung, ELSTER, Finanzamt, accounts, Depot, receipts, Belege, donations and business costs (EÜR), or filing documents into the vault or HomeLab share."
---

# fin — the finance vault

One SQLCipher-encrypted file, reached through `fin`. The CLI does deterministic work (PDF text, OCR, hashing and backups); you do judgment. Run `fin --help` for the complete command and flag list.

## Unlock

There is no unlock step and no idle lock: `fin serve` on the mini opens the vault at start and keeps it open. The MacBook forwards to it, and agents on the mini reach it through `fin serve`. Batch questions into one `fin sql` call. The only 1Password prompts are `fin sync ing`, `fin ing read` and credentials import, which run from the MacBook. A "vault is locked" error means the key read at start failed or someone locked it: read `~/Library/Logs/finances.out.log` and restart `com.jkrumm.finances`. `fin doc add` paths must exist on the mini.

Only the MacBook runs `fin sync ing`, `fin ing read`, credentials import, init, restore and document retrieval. The mini service syncs ING. Remote mode on the MacBook uses the mini's vault over SSH; file paths remain local and are copied.

## Commands

| Command | Use |
|-|-|
| `fin status --json` | Health, counts and latest bookings |
| `fin doc add <file> --kind <k> --year N --issuer <i>` | Store a document, deduplicating by hash and extracting text |
| `fin doc inbox [<dir>] [--dry-run] [--no-split] [--json]` | Split, classify and file scans on the share with a brain index note; doubtful items go to review |
| `fin doc inbox fix <share-path>` | Correct a filed document; decisions teach issuer lookup |
| `fin doc list --year N --json` | Find vault documents |
| `fin doc text <id>` | Read extracted text; for inbox-filed documents read the `.txt` beside the share file |
| `fin doc get <id> --out <path>` | Write decrypted document bytes to an explicit path |
| `fin doc reextract --missing` | Re-run missing text extraction or OCR |
| `fin doc set <id> --kind <k>` | Correct document metadata |
| `fin account list --json` | List accounts |
| `fin sql "<select>" --json` | Run one read-only SQL statement |
| `fin sync ing --dry-run` | Preview live bank sync; normal sync reconciles balances and depot holdings |
| `fin ing read` | MacBook: sync, then read securities documents, orders and plans; requires an ING app approval |
| `fin credentials list --json` | Credential names and update dates, never values |
| `fin import ing`, `fin import wertpapier`, `fin import bison`, `fin import paypal` | Import bank statements, securities executions, crypto reports or PayPal transactions; reconcile and avoid duplicates |
| `fin tx list --json`, `fin tx counterparties --json`, `fin tx rule list --json` | Transactions, counterparties and tagging rules |
| `fin tax euer --year N --json` | Recompute EÜR with entries, sums, assets and unlinked bookings |
| `fin tax item add`, `fin tax asset add`, `fin tax skip add` | Tax entries, asset register and candidates deliberately left out; each also supports listing |
| `fin tax days list --year N`, `fin tax profile set` | Day budget and tax form fields; profiles can also be listed |
| `fin tax sheet --year N` | Render the tax sheet and differences from the last recorded sheet; `--record` stores it in the vault |
| `fin tax check --year N --json` | Check evidence, bookings, days, profile and recorded sheet; exits 1 on differences |
| `fin depot trades --json`, `fin depot positions --json`, `fin depot performance --json`, `fin depot check --json` | Trades, holdings, performance and reconciliation |
| `fin depot order add` | Orders recorded by hand or read from the bank; supports listing |
| `fin market watch add`, `fin market sync`, `fin market status --json` | Public price watchlist, sync and coverage; no vault key needed |
| `fin market sql "<select>" --json` | Read-only DuckDB queries over market data |
| `fin etf facts <ISIN>`, `fin etf holdings <ISIN>`, `fin etf overlap <ISIN> <ISIN>`, `fin etf lookthrough` | ETF facts, holdings, overlap and depot lookthrough; only lookthrough needs the vault |
| `fin backup`, `fin backup list`, `fin restore <file>` | Encrypted snapshots; end every batch of writes with an explicit backup |

Document kinds include `finanzamt-schreiben`, `steuerbescheid`, `lohnsteuerbescheinigung`, `gehaltsabrechnung`, `kontoauszug`, `depot`, `rechnung`, `spende`, `gewerbeanmeldung`, `vollmacht`, `finanzierung`, `vertrag` and `other`. Reuse a fitting kind; add a new one only when none fits, and say so.

## Recipes

```sh
# Documents for a tax year
fin doc list --year 2025 --json

# Full-text search across documents
fin sql "SELECT substr(id,1,12) id, filename, kind FROM documents WHERE text LIKE '%Zuwendungsbestätigung%'" --json

# Outgoing payments by counterparty
fin sql "SELECT counterparty, count(*) n, sum(amount_cents)/100.0 eur FROM transactions WHERE booked_on LIKE '2025-%' AND amount_cents < 0 GROUP BY counterparty ORDER BY eur" --json
```

## Filing documents

Find a filed scan through the brain's `Areas/Documents/` index and the `.txt` beside the original on the share. File batches with `fin doc inbox`. For a file handed over directly:

1. Add it with kind, year and issuer.
2. Copy it to the HomeLab `Dokumente` share: `Steuer/<year>/` for tax, `Firma/<year>/` for business costs, or `Finanzen/<Bank>/<year>/` for statements (year of the period covered). Name it `<YYYY-MM-DD> <Issuer> <What>.<ext>` using the document date.
3. Never delete the original before both steps succeed.

If the share is not mounted and backup is skipped, tell the owner; do not work around it.

## Hard rules

- No personal data in this public repo, including code, tests, docs or commit messages.
- Decrypted files only via `--out` into a `mktemp -d` directory; delete it when done.
- Not tax advice: state facts with sources and identify judgment calls and their evidence as risks.
- For browser work the owner logs in and presses every final submit.
