# Mail secrets

Every credential the mail stack holds, and who reads it. A value is never written here; `op://` references only. The core's env
file is `~/.mail-core/env.tpl`, written by `make mail-core-setup` from `MAIL_CORE_ENV` in the Makefile; the core resolves it
through `secrets-run` at launch, so a changed value needs `launchctl kickstart -k gui/$(id -u)/com.jkrumm.mail-core`.

## The mail core (`op://mini/mail-core`, `op://mini/google-mail-oauth`)

| Reference | Reader | Holds |
|-|-|-|
| `mail-core/BRIDGE_USER`, `BRIDGE_PASSWORD` | the core (`IMAP_USER`, `IMAP_PASSWORD`) | the one Proton Bridge login for the whole Proton account (Bridge in combined mode) |
| `mail-core/MAIL_FROM_NAME` | the core (`MAIL_FROM_NAME`) | the name recipients see beside the address; not a secret, kept here because this repo is public |
| `mail-core/BRIDGE_ADDRESSES` | the core (`IMAP_ADDRESSES`) | the Proton addresses the core makes an account of; a new address is one more entry, no new credential |
| `mail-core/GOOGLE_ACCOUNT` | the core | the Gmail account it reads through the API (no Gmail password is held) |
| `mail-core/GOOGLE_TOKEN_KEY` | the core | encrypts the stored Google refresh token |
| `google-mail-oauth/CLIENT_ID`, `CLIENT_SECRET` | the core | the Google OAuth client |
| `google-mail-oauth/REDIRECT_URL` | the core and Argo (`MAIL_CORE_REDIRECT_URL`) | the callback on the mail door |
| `mail-core/ARGO_TOKEN` | Argo presents, the core verifies (caller `argo`) | read routes |
| `mail-core/SESSION_TOKEN` | Argo's Cleanup page presents, the core verifies (caller `session`) | the only caller that may execute or dismiss a cleanup batch |
| `mail-core/FINANCES_TOKEN` | the finances service presents, the core verifies (caller `finances`) | read routes |
| `mail-core/WRITER_TOKEN` | `argo mail` presents it only when a command sets `MAIL_TOKEN_REF` to it, the core verifies (caller `writer`) | read and write routes: drafts, labels, flags, calendar events; never sends |
| `mail-core/TOKEN_VERIFY` | the core's live write check (argo's `make verify-mail-core-writes`) presents (caller `verify`) | write routes |
| `mail-core/AGENT_TOKEN` | `argo mail` presents (argo's CLI reads the ref from `~/.mail-core/cli.env.tpl`), the core verifies (caller `agent`) | read routes |
| `mail-core/PASSKEY_ORIGIN` | the core (`MAIL_CORE_PASSKEY_ORIGIN`) | the origin Argo's dashboard is served from, for the passkey check; not a secret, kept here because this repo is public |
| `mail-core/GATEWAY_DOOR_TOKEN` | the core (`LLM_API_KEY`) and the inference gateway's door-token file (`scripts/door-token.sh`) | the classifier's door on the gateway |
| `argo/GATEWAY_DOOR_TOKEN` | Argo (caller `argo`, its streaming coach call) and the gateway's door-token file (`make argo-door-setup`) | Argo's own door on the gateway, so its usage is counted apart from `mail-core`; not a mail credential, listed beside its sibling |

Telemetry needs no secret: the env file names the host agent's loopback receiver (`OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4417`,
`docs/host-agent.md`), which holds the ingest key.

## Agent sessions

Reads need nothing: `argo mail` presents the read-only `agent` key. A write the owner asked for in this session runs with
`MAIL_TOKEN_REF=op://mini/mail-core/WRITER_TOKEN` on that one command; nothing exports it.

## The send door (`op://vps/email-gateway`)

The email-gateway container reads this item through `vps/apps/email-gateway/.env.tpl`: `SECRET_KEY`, `SES_*`, `RECEIVER_EMAIL`,
`SY_SERENDIPITY_RECEIVER_EMAIL`, `ADMIN_PASSWORD`, `API_KEY`, `SY_SERENDIPITY_READ_KEY`, `SHUTTERFLOW_SECRET_KEY`. The VPS holds no
mailbox credential and opens no IMAP connection. A rotation also refreshes the callers: `SECRET_KEY` in `vps/.env.tpl`,
`vps/apps/fpp/.env.tpl` and sy-serendipity's Netlify environment, `SY_SERENDIPITY_READ_KEY` in the latter,
`SHUTTERFLOW_SECRET_KEY` in `vps/apps/shutterflow/.env.tpl`.

## Bridge

The Bridge on the homelab runs in combined mode. Its login lives in `mail-core/BRIDGE_USER` and `BRIDGE_PASSWORD` and changes on a
re-login or a mode change; read it with `info 0` in the Bridge CLI and put it with `secrets-run put --replace`. The homelab's
`docs/proton-bridge.md` describes the container. Sending uses the same login on `SMTP_HOST` and `SMTP_PORT=1025`.

A new Proton address is one more entry in `mail-core/BRIDGE_ADDRESSES` (comma-separated, written the same way, then a core
restart); without it the mail of that address is filed under the login's account.

Switching the mode or a new login: follow homelab's `docs/proton-bridge.md` §Switching mode or re-login. Stop the core first: a
running core reads a Bridge that changed under it and files mail in the wrong accounts.
