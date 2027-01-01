---
type: Runbook
title: MacBook-only subsystems
tags:
  - engineering
  - macbook
timestamp: 2026-09-07
description: The subsystems of the MacBook: opbackup and the secrets auto-reseed, battery charge limiter, LibreGet settings, Basalt Lab delivery, runner mode, light/dark push, database tunnel, HomeLab SMB keepalive (both Macs), ForkLift as the file viewer, and the tailnet-facing sshd on :2222.
---

# MacBook-only subsystems

These run on the MacBook (`iumac`), and `make setup` skips them on the mini; only the HomeLab Samba keepalive runs on both Macs.

## opbackup + secrets auto-reseed

`opbackup` (`scripts/backup-1password.py`) exports every vault, age-encrypts it in
memory, rsyncs the ciphertext to homelab. The same hourly agent also reseeds the
mini's secrets cache.

| Command | Does |
|-|-|
| `make opbackup-setup` | Stamp from the newest remote backup, install + load the agent |
| `make opbackup-check` | Run the guard once; prints what stopped it. `FORCE=1` backs up now |
| `make opbackup-seed-test` | Hermetic reseed-guard regression suite |
| `make opbackup-teardown` | Unload + remove (stamps kept) |

**Never make it unattended.** Why, the guards and the reseed trigger: `docs/opbackup.md`.

## Battery charge limiter

[`batt`](https://github.com/charlie0129/batt) holds the charge at a cap (default
**80%**) via a root LaunchDaemon. The binary ships in the Brewfile; the daemon and
cap are opt-in; `batt-setup` and `batt-limit` self-gate on an internal battery (no-op on the
mini).

| Command | Purpose |
|-|-|
| `make batt-setup` | One-time: daemon + cap + daily-reset agent (`LIMIT=N`) |
| `make batt-limit LIMIT=100` | Change the cap now |
| `make batt-limit LIMIT=100 DAYS=7` | Same, plus pause the daily 80% reset for 7 days |
| `make batt-status` | Charging state + limits, and the resume date if paused |

A 09:00 LaunchAgent resets the cap daily — that is what makes a 100% boost
*temporary*; `~/.config/batt/pause-until` (epoch stamp, from Tinycast's "Pause days"
field or `DAYS=N`) suspends it for travel, and a cap set with no `DAYS` clears the
file, so that doubles as cancel. Changing the resting default means editing both
`battery/batt-reset.sh` and `LIMIT ?= 80`. Launcher control is the **Battery**
command of the `tinycast-extensions` repo (status via `batt status --json`, limit
changes via `launcher/battery-limit.sh`, so the pause logic lives in one place).

## LibreGet download settings — `make libreget-settings`

The managed keys are data in `dotfiles-private/libreget/download.json`; `scripts/libreget-settings.sh` merges only those keys into the app's settings file (the app keeps the rest). It quits and relaunches LibreGet around the write, backs the file up once a day, and `--check` only reads. Standalone, never in `make setup`, and refused on the mini.

## Ardia settings — `make ardia-settings`

The managed keys are data in `dotfiles-private/ardia/settings.json`; `scripts/ardia-settings.sh` sets them in the running app through `ardia call settings.set` (Ardia has to be open), not in `~/.config/ardia/config.json`, which Ardia's source leaves `newTabUrl` out of. ⌘T opens the command bar over the current page (`newTabOpens` `commandBar`): open tabs before typing, history and bookmarks while typing. The start page is the first tile. `newTabUrl`, its tailnet door, counts again once `newTabOpens` is `page`. `--check` reads only. Standalone, never in `make setup`, and refused on the mini.

Do not test the new-tab page with `ardia run newTab`: the CLI command opens a blank tab with the command bar, another code path than ⌘T and the menu item, which open the address.

## Ardia sidebar — `make ardia-sidebar`

Tiles and folders are data in `dotfiles-private/ardia/sidebar.json`, in sidebar order; `scripts/ardia-sidebar.ts` adds, names, files and orders them in the focused window's profile. It never removes a pin: one the file does not know is named in the output and stays. An entry is found by its name, so renaming one in the file while its address changes too adds a second pin. `--check` reads only. Standalone, and refused on the mini.

Ardia Sync stays off: one Mac runs Ardia, and the two files restore it. History, logins and extensions are not in them.

## Basalt Lab delivery — `make basalt-lab-setup`

The dev host pushes Basalt Lab builds into `~/Inbox/mini/basalt-lab/` with `macbook-file put`; `com.jkrumm.basalt-lab-install` (WatchPaths on that folder, then every 300 s) installs them. No dialog and no click: the delivery spike (basalt-native-lab `docs/spikes/delivery.md`) found no quarantine flag on a file that arrives this way.

| Inbox file | Installed to |
|-|-|
| `app-<arm>-<version>.zip` | `~/Applications/Basalt Lab/<Name>.app`; the old copy is kept as `.previous`; `installed.json` is rewritten |
| `tool-<name>-<version>.zip` | `~/BasaltLab/bin/<name>/<version>`; the `current` link moves to it |
| `rating-<campaign>.zip` | `~/BasaltLab/rating/<campaign>/` |

Each zip goes with `<zip>.sha256`, sent last: a zip without one waits. Installed, the zip and its sidecar move to `basalt-lab/done/`. Refused, they move to `basalt-lab/rejected/` with a `.why` file. Deferred, they stay: `~/BasaltLab/run.lock` exists (a run is reading the files), or the zip is still growing.

- An app's Team ID is pinned at the first install (`~/BasaltLab/team-id`); another Team ID is refused.
- An app's `CFBundleShortVersionString` must equal the version in its zip name.
- A running app keeps its old copy until it restarts: the installer never quits an app.
- The quarantine state is recorded in `installed.json`, not stripped.
- The dataset is fetched and verified once per manifest (`~/BasaltLab/bin/lab/current/dataset/manifest.json`), marked `~/BasaltLab/dataset/.fetched-<sha256>`.
- Log: `~/Library/Logs/basalt-lab-install.log`. Test: `make basalt-lab-install-test`. Teardown: `make basalt-lab-teardown` (the installed apps and `~/BasaltLab` stay).

## Runner mode — `make runner-mode-setup`

The MacBook as a test runner for the software factory: while eligible it stays awake and offers step slots. `com.jkrumm.runner-mode`
(KeepAlive) runs `scripts/runner-mode.sh watch`, one tick every 10 s. `ssh iumac dotfiles-sync` converges it.

| Command | Effect |
|-|-|
| `runner-mode on` / `off` / `auto` / `off forever` | The mode (default `auto`: either at home and used within the last 48 h, or anywhere with the HDMI dummy plugged in; on mains power, or on battery above the floor). `off` ends at the next 06:00 local time; `off forever` stays until changed; `on` and `auto` have no expiry |
| `runner-mode battery <percent>` / `off` | The floor of `auto` on battery (default 50, kept in `~/.config/runner-mode/battery`); `off`: `auto` serves on mains power only |
| `runner-mode home set` / `clear` | Remember the current network as home: the default gateway's MAC address, since macOS redacts the SSID. A full-tunnel VPN hides the gateway, so `auto` then reads as away |
| `runner-mode status [--json]` | What it offers and why not |

**On battery** (`batteryPct` in the status):

| Mode | Serves |
|-|-|
| `auto` | wherever it would on mains power, at or above the floor (50 %). Below it, nothing, until the charge is 10 points above the floor or mains power is back. In Low Power Mode nothing |
| `on` | down to 20 %, then nothing until mains power is back; the `battery` setting does not move this floor |

Below a floor the Mac is not eligible: `battery-low`, 0 slots, no `caffeinate`, and running steps drain as on `off`. An unreadable charge counts as under the floor, unreadable power settings as Low Power Mode. The weak-charger and settling rules apply on mains power only, and the VM is never grown on battery.

**The HDMI dummy** (UGREEN, no screen behind it) is the owner's sign that the Mac is left to work: `auto` then serves in any network and without the 48 h limit, and the lid can be closed, since macOS counts the dummy as a display (`AppleClamshellCausesSleep = No`, read with it plugged in on 2026-12-26). The loop knows it by the maker and serial number in its EDID (`dummy_plugged`); another dummy needs its own there. Pulled out, the rules for home apply again.

Every 30 s the loop posts gauges to host-agent's loopback receiver (`127.0.0.1:4417`, `service.name=runner-mode`, 2 s at most, failure ignored) for Argo's Machines page: `runner.steps.running`, `runner.slots.offered` and `runner.state{state,reason}`. `battery` among the reasons is information while it serves. States: `serving` (steps run), `in_use` (no steps, the owner at the keyboard), `idle`, `off`, `away` (not at home).

| While | It does |
|-|-|
| eligible | `caffeinate -ims` (no idle sleep); starts the Colima profile `steps` (10 CPU, 10 or 18 GiB, Rosetta, only `~/.factory-steps` mounted), never the `default` profile |
| on a charger below 60 W, or under 1 min back on mains power (`auto`) | `blocked`, 0 slots, awake, the VM stays. A 20 W charger dropped out under a step's load four times in ten minutes (2026-12-22), and each drop put the closed Mac to sleep. A weak charger notifies once a day |
| lid closed and undocked | nothing holds the Mac: it sleeps; `blocked`, 0 slots, the VM stays for the reopen |
| not eligible, not absent | 0 slots at once; `caffeinate` is released at once on battery or away, and at home on mains power (`off`) once the steps are done. The VM stops once it has been empty and unwanted for 2 min (at once for `off`), so a short loss of power or Wi-Fi costs no VM start; with a step running after 30 min at the latest, after 5 min away from home (the factory has given that step up and runs it elsewhere) |
| absent (`auto`, no input for 48 h, no HDMI dummy) | holds `caffeinate` while the steps drain (a container runs, 30 min at the latest), then releases it: the Mac sleeps on its own. The next keypress serves again |

**Slots and VM size:** the MacBook offers 6 steps while in use and up to 8 after 10 minutes without input, once the VM is large (18 GiB, or 14 GiB with the lid closed). Both are caps: the factory grants a step only where its memory and cores fit in the VM. A `state` other than `serving` offers 0.

| While | VM |
|-|-|
| in use | 10 GiB (up to 6 steps; the factory places what fits) |
| 30 min without input, and the Mac has room (below) | restarts at 18 GiB, at most one resize an hour |
| HDMI dummy in, lid closed, 10 min without input | restarts at 18 GiB, or at 14 GiB where 18 finds no room and 14 leaves the Mac 6 GiB |
| input returns on the large VM | restarts at 10 GiB, no hourly limit |

The size changes only with a restart, because Virtualization.framework returns no guest memory while a VM runs (lima-vm/lima issues 4220 and 2789; balloon pull request 4828, open with Lima 2.3.1). A resize offers 0 slots (`vm-resizing`) until no container runs, at most 5 minutes, then restarts the VM. A cut-off step rejoins the factory's line by itself. Input during a grow's wait drops the grow; a failed start retries at 10 GiB.

**Other Colima VMs.** The Mac's memory is shared with the other Colima profiles: the owner's `default` and the Big Step lab's `bigstep` (8 GiB). The large size needs room: the Mac's memory, minus every other running profile's memory, minus 18 GiB, must leave at least 8 GiB (`MEMORY_FREE_GIB`, for macOS and the owner's apps). Without the room a start is small, and `status` names `memory-shared` once input has been idle 30 min. A large VM that another profile starts beside drains and restarts small, like a returning owner; when that profile stops, the grow returns after the idle time, under the hourly limit. The loop starts, stops and resizes only the `steps` profile.

**The VMs' clock** (`colima/vm-clock-guest.sh`, every 60 s on each running VM of `steps` and `bigstep`): Lima's guest agent set the guest clock backwards about every 40 s under load (about 100 ms each, lima-vm/lima issue 5543, no released fix), so a test comparing timestamps failed at random. Once `systemd-timesyncd` is synchronised the agent loses `CAP_SYS_TIME` and timesyncd alone owns the clock, polling at most every 64 s; a guest more than 5 s behind the Mac (after a sleep) is set forward, never back. The agent then logs `SyncTime: failed to set system time` instead of stepping. A change or a failure is one line `vm clock <profile>: …` in `runner-mode.log`. Remove it once a Lima release fixes 5543.

**No root.** A closed lid keeps the Mac awake only where macOS does so itself: docked (`ioreg`'s
`AppleClamshellCausesSleep = No`), but that key also answers
`Yes` while the owner works on an external display (2026-12-22). So the proof is the loop itself: a lid closed for 2 min with no gap
over 60 s between two ticks is a Mac that stays awake, and it serves; a gap starts the 2 min anew. Do not add a sudo rule for `pmset -a disablesleep`: the MDM empties `/etc/sudoers.d`
within a minute, and that control is not worked around. A VM that does not start notifies (after 2 min, at most once a day).
Logs: `~/Library/Logs/runner-mode{,-colima}.log`.

### File churn on the MacBook

Issue 4595. The steps VM mounts `~/.factory-steps` (bare repos, slot copies, bun cache) from macOS, so a step's installs and deletes inside the VM are macOS file events, handled by the MacBook's `fseventsd` beside the owner's work. `make runner-mode-setup` now installs the same recorder as the mini (`make host-churn-setup`, `make host-churn MINUTES=60` reads it; the measurements and the figures are in `docs/remote-dev.md` §File churn) and ends with `make steps-host-check` (read-only, WARN only):

| Check | Reads | 2026-12-03 |
|-|-|-|
| Spotlight | `mdutil -s` of the volume that holds `~/.factory-steps` | off (Data volume: `Indexing disabled`). A folder-level marker does not hold (`docs/spotlight.md`: `.metadata_never_index` is ignored, a `*.noindex` name is honoured but the folder's name is the factory's), so the volume's setting is what counts; turning it on again is an owner step (`sudo mdutil -i off`), the MDM empties sudoers |
| Steps VM disk | `df` in the VM | 7 % of 19 GB (`colima` profile `steps`, 100 GiB disk file); WARN over 80 % with the `fstrim` command |
| Folder size | `du` | info: 4.0 GB basalt-ui slot copy, 122 MB bare repo |

**What does not fit here.** A separate APFS volume or `no_log` does not lower `fseventsd`'s work (measured), the owner's sudo is wiped by the MDM, and his media and metadata agents (`photoanalysisd`, `mediaanalysisd`, `mds`) are left alone: they read 0 to 1 % idle. **Inside the VM** bun installs with `hardlink` (Linux's default; clonefile is a macOS call), which the measure puts at 11 s of `fseventsd` CPU for a 43 000-file install against 0.4 s by clone, and every file of it is a host event over the mount. The cure is slot copies and cache on the VM's own disk, which is the factory's layout (a signal went to software-factory); `~/.factory-steps` stays what it mounts today.

### Status contract (schema 2)

`runner-mode status --json` is read by software-factory (the step host probe, with `--probe`, which records `factoryLastSeen`),
tinycast-extensions and `mac-guest`
(`power`, `idleSeconds`). Adding a key is compatible; renaming or removing one bumps `schema`.

```json
{"schema":2,"at":"<ISO time>","mode":"on|off|auto","state":"serving|blocked|off","eligible":true,"reasons":["<word>"],
 "home":true,"dummy":false,"power":"ac|battery","batteryPct":76,"lidClosed":false,"idleSeconds":0,
 "vm":{"profile":"steps","running":true,"cpus":10,"memoryGiB":10,"docker":"unix://<home>/.colima/steps/docker.sock","arch":"aarch64"},
 "slots":{"offered":4,"inUse":1,"why":"idle|in-use|draining|off"},"factoryLastSeen":"<ISO time>|null"}
```

- `state`: `serving` = eligible, the VM runs with no resize under way and no closed lid is about to sleep the Mac, on power that holds; `blocked` = eligible but one of these is missing; `off` = not eligible.
- `reasons`: `mode-off`, `away`, `absent` (`auto`, no input for 48 h), `home-unset`, `battery` (on battery, also while serving), `battery-low`, `low-power` (Low Power Mode on battery, `auto`), `weak-charger`, `power-settling`, `lid-closed`, `vm-down`, `vm-starting`, `vm-resizing`, `vm-no-dns` (no name resolves in the steps VM: nothing is offered; looked at every minute, and a stale resolver is derived again first with `colima/vm-dns.sh`), `memory-shared` (idle 30 min, the Mac's room taken by other Colima profiles), `factory-unseen` (information only: no probe for 15 min).
- `vm.memoryGiB` is 10, or 18 after a long idle where the Mac has room (see Other Colima VMs above).
- `dummy`: the HDMI dummy is plugged in.
- `batteryPct`: the charge in percent, `null` when unreadable.
- `home` is `null` while no home network is recorded. `slots.inUse` counts the containers in the steps VM that do work, and is `null` when docker does not answer for them. A warm box (`factory-box-*`) holding only its `docker-init` and agent waits for a run: it counts in neither `slots.inUse` nor `runner.steps.running` and holds no resize, stop or `caffeinate`.

## Light/dark — `com.jkrumm.appearance-sync`

The Herdr app follows the system appearance itself (theme `one-zinc-{light,dark}`, `docs/theme.md`). What it
does not do is tell the programs inside its terminals: an unattached core terminal answers OSC 10/11 with fixed dark
colours and a running program gets no `?997` push on a switch (`docs/herdr-core.md` fact 6). The agent `WatchPaths` the
global preferences plist, so it also fires on unrelated preference writes (no-ops) and lags a flip by ~7-10 s
(cfprefsd flush + launchd throttle). Installed by `make setup`, skipped on the mini.

**Claude and OpenCode terminals follow too, here and on the mini.** Claude Code on `theme: auto` flips on a DEC 2031
report plus the OSC 11 answer it re-queries; OpenCode's opentui renderer needs the report **and both** OSC 11
(background) and OSC 10 (foreground): the report alone only makes it re-query, and a missing colour leaves it dark. So
on a change the agent runs `scripts/claude-appearance.sh light|dark` for this machine, then on the mini over
`ssh mini … claude-appearance.sh light|dark` (BatchMode; a failed push retries on the next preferences write). The script
sends the bytes as raw input over `terminal.attach` (`scripts/hc-raw-input.ts`, because `hc send` always adds Enter) to
every live terminal running `claude` or `opencode`, and records the mode in `~/.local/state/claude-appearance`. The `oc`
wrapper replays it into a new OpenCode terminal at 0.4 s (early enough to beat opencode's first paint) and Claude's
SessionStart hook (startup and resume) ~3 s after start. Live flip, no redraw, nothing typed into the prompt; editing `~/.claude.json` does
nothing to a running session.

## Database access — `make db-tunnel-setup`

A `KeepAlive` LaunchAgent holding one `ssh -N` with every `-L` in
`dbtunnel/tunnels.conf`; **the database ports are the real port + 30000** (33306,
36379), the VPN web site keeps 24443. Four launchd traps to hold onto, the reasons in the comments of `dbtunnel/db-tunnel.sh` and
`dbtunnel/tunnels.conf`: launchd's `SSH_AUTH_SOCK` has zero identities, `IdentityAgent`
needs literal quotes, `ControlMaster=no`+`ControlPath=none`, and ssh must stay in
the foreground.

## HomeLab Samba — `make smb-keepalive-setup` (both Macs)

macOS never reconnects an SMB mount after sleep or a network change; the stale
mount then blocks the first Finder/`stat` that touches it.
`com.jkrumm.smb-keepalive` runs `smb/smb-keepalive.sh` under `jobrun` (graded by
`jobs-grade`) every 60 s and on every
network change (`WatchPaths` on `/Library/Preferences/SystemConfiguration`): per
share in `dotfiles-private/smb-shares.conf` (it names the server, so not here),
`:445` unreachable → log "skipped", exit 0; mounted and the bounded probe
hangs or fails (twice, for a fast failure) → `diskutil unmount force` + remount; absent and `automount yes` →
mount. Every call is bounded and a hung one is abandoned, never waited on. A row's
optional fifth field (`macbook`|`mini`) scopes it to one host. `make smb-keepalive-setup`
also links `smb/nsmb.conf` → `~/Library/Preferences/nsmb.conf` (`soft=yes`, SMB3-only,
no NetBIOS, no multichannel — each key checked against nsmb.conf(5)); `make setup`
runs it on both Macs. `make smb-keepalive-status` shows the launchd state and the log tail,
`make smb-keepalive-test` the hermetic suite (fake mount table; hanging-`stat`, silent-server, dropped-session and EPERM fixtures).

**The probe differs per host, because macOS lets a launchd job only stat an SMB mount.** Reading one
(`ls`, `cat`) needs the Network Volumes grant (`kTCCServiceSystemPolicyNetworkVolumes`) for the job's
program, which under `jobrun` is `bun` at a versioned Cellar path: the grant drops with every bun
upgrade, and without it the read answers `Operation not permitted` or hangs on a prompt nobody sees
(the first mini deploy force-unmounted a healthy share every minute that way, 2026-11-14). So:

| Host | Probe | Why |
|-|-|-|
| mini | `stat <mount>` + `stat <mount>/<a name that cannot exist>`, no read | the lookup has to reach the server and needs no grant: a healthy share answers `No such file or directory`. Measured through a local forwarder in front of the share: a **silent** server (packets dropped) hangs the lookup; a **dropped session** (connection reset) answers `Operation timed out`. `stat` of the root alone is answered from cache; `df` is too, and `smbutil statshares` hangs under `jobrun` (it works from a plain `/bin/sh` launchd job, which is how the first fix attempt missed it) |
| MacBook | `stat` + `ls -a` | runs in the GUI session, where the read works |

An `Operation not permitted` from any probe is "cannot probe" (logged, mount left alone), never "stale".

**Volatile rows.** A row's sixth field, `volatile` (after an explicit scope: `… yes macbook volatile`), marks a share whose
volume can be absent on the server, like the mini's external SSD (`docs/external-ssd.md` §Share). A mount that fails there logs
`<share>: unavailable (volatile share, …)` and does not count toward the job's exit code, so an unplugged or locked drive does not
turn the job red every minute and file a background-job Issue; the next run mounts it when the volume is back. A stale mount of
such a share is still force-unmounted first. A row's user `-` leaves the user out of the mount URL: the mini's
shares are mounted by Finder as the Apple ID's Kerberos identity (the mount table shows a `com.apple.idms…` user), so a URL naming
the mini user matches no credential and `osascript mount volume` waits on a login prompt until the 45 s bound (measured
2026-11-15: a force-unmounted EXT never came back). Mini-served shares (`EXT`, the home folder) are scoped `macbook`: the mini reads its
own disk.

| Host | Mount | Password | Mount point |
|-|-|-|-|
| MacBook | `osascript mount volume` | HomeLab shares: the login Keychain entry Finder saved (mount each once in Finder with *Remember* first). The mini's shares: none, a row user of `-` signs in with the Apple ID's Kerberos ticket | `/Volumes/<share>` |
| mini (cache backend) | `mount_smbfs` through `expect`, in a transient launchd job (`smb/smb-mount.sh`) | `op://homelab/samba/PASSWORD` from the secrets cache (`secrets-run read`, never `op`); a missing ref → `make secrets-reseal-request` | `~/HomeLab/<share>`, created for the attempt and removed again when the mount fails |

The mini's password never enters the keepalive process: `smb/smb-mount.sh` runs as a transient `launchctl submit`
job of its own, reads the ref from the secrets cache and hands it to `mount_smbfs` through a pty (`smb/smb-mount.exp`:
`mount_smbfs` asks on its terminal, `expect` answers from a pipe). So it is in no argv (`ps`/`pgrep -fl` show only the
user, server, share and mount point), no file, not the plist, the log or the environment. **The separate job is the
fix for a hang, not a style choice:** under `jobrun` the responsible process is bun, and `mount_smbfs` from there hangs
before it asks for anything (an argv mount hung > 20 s under `jobrun`, 1 s from a submitted job and from a terminal;
the first mini deploy saw the same as a 45 s mount timeout), most likely the same Network Volumes cause as the probe above (not proven: the prompt itself is not observable headless).
The keepalive waits for the job's status file, bounded, and removes the job (`submit` jobs restart after they exit).
(Keychain was the other candidate for keeping the password out of argv: `security add-internet-password -w` takes the
secret in argv or on a pty prompt itself, and a login-keychain item would sit at rest, which the age-encrypted cache
avoids.) The mount point is removed again
whenever the share is not mounted (an empty directory would swallow a copy while the
HomeLab is down). That account can
delete on the HomeLab shares, unlike the `hl` S3 key — the ref's comment in
`headless.refs` carries the blast radius. A HomeLab that is down at boot delays and fails
nothing: the run logs "skipped" and exits 0. Teardown (the rollback): `make
smb-keepalive-teardown` unloads the agent, removes the plist, the jobrun state and the
`nsmb.conf` link; mounts stay until unmounted (`diskutil unmount force ~/HomeLab/<share>`).

## ForkLift — `make forklift-setup`

ForkLift 4 is the file manager on the MacBook. It replaces Finder for browsing and has its own SFTP and S3
connections, so it does not depend on the SMB mounts being up. The cask installs to `~/Applications`
(the account is not an admin) and the app updates itself. `make forklift-setup`, run by `make setup`,
makes ForkLift the file viewer (`NSFileViewer` plus the one `public.folder` handler, so Reveal in Finder
and folder opens land there; apps read it at launch) and links `forklift-zed`. `make forklift-off` hands
both back to Finder. The Desktop, the Dock's Finder and Trash icons, and Open/Save dialogs stay Finder.

Favorites (and tools) live in ForkLift's database in its group container, with passwords in the Keychain; there is no supported file format, so they are made in the
app once. Make each from a new window's connect form: a form saved as a favorite stays bound to it, and
the next favorite saved from it gets the same id, which the sidebar then shows as one row. iCloud sync of
favorites stays off (`cloudSync`, written by `make forklift-setup`): synced rows came back after a local
delete. A broken database is reset by quitting ForkLift and moving `Favorites.sqlite*` out of its group container:

| Favorite | Kind | Values |
|-|-|-|
| mini | SFTP | server `mini`, user `jkrumm`, private key `~/.ssh/id_ed25519_mini`, path `/Users/jkrumm` |
| HomeLab SSD, HomeLab HDD | Amazon S3 | `op://homelab/s3-admin`: `ENDPOINT` without `https://` as the server, the key pair as access and private key; path `/ssd` / `/hdd` |

The SMB shares need no favorite: mounted ones are listed under Shares by themselves.

Full Disk Access: the app is in `~/Applications`, which the System Settings picker does not
start in: press ⇧⌘G in it and enter `~/Applications/ForkLift.app`.

What lives where: `make forklift-setup` writes ForkLift's preferences from `config/forklift/` while
the app is closed: the One Zinc themes (`themes.json`, the palette of `docs/theme.md`; the `theme`
key takes one id, so it stays One Zinc Dark), Zed as the default editor (`editors.json`) and Ghostty
as the terminal (`TerminalApplication` 5). Favorites and tools are rows in ForkLift's local database
(iCloud sync stays off, above), never written from here: the mini SFTP favorite
(`publicKeyPath` set, no password) and the "Open in Zed" tool, which runs
`~/.local/bin/forklift-zed "$SOURCE_HOSTNAME" $SOURCE_SELECTION_PATHS` for local and remote
selections (a local one opens in Zed, one on the mini over Zed's SSH remoting).

`hl` stays the agents' and scripts' path to the buckets. `hl mount` overlaps with the S3 favorites and
stays for apps that need a filesystem path. ForkLift's Sync is not used for the brain vault: it syncs by
git (`docs/brain-access.md`), and a second copier would fight it.

## The reverse reach — mini → iumac on :2222

`ssh iumac` from the mini lands on a userland sshd on the MacBook's `:2222`
(MDM owns the system `:22`): `ssh iumac '<cmd>'` runs any command on the MacBook and `ssh -t iumac` opens a shell.
Full setup, the verbs the dispatcher `scripts/iumac-gate.sh` serves, the identity model (`ssh iumac` carries none; a dotfiles pull is the verb `dotfiles-sync`; another checkout under `~/SourceRoot` is `repo-pull <name>`; files in any folder, the protected ones included, go through `file-ls|get|put` (mini: `macbook-file`); work that needs the human goes through `ask-human --cmd`) and the ACL grant: `docs/remote-dev.md` §mini → iumac.

---

Owning doc for the rest of the remote-dev model: `docs/remote-dev.md`. Map:
`docs/architecture.md`.
