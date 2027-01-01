# mac-guest: GUI checks of native apps in a throwaway macOS guest

A native app is checked in a fresh macOS VM, not on the host's screen: the guest has its own desktop session, so the host's console can be locked, and no lock setting or permission of the host changes. It runs on the mini and on the MacBook. `mac-guest --help` lists the verbs.

```sh
mac-guest run --copy build/My.app --copy scripts/ui.sh --grant com.example.myapp-driver --out .frames myapp -- bash ui.sh
```

Every `--copy` lands in the guest's `~/work` (sent as one compressed stream, and sent once more when `tart exec` drops it; a second failure exits 125 with the reason), the command runs there in the desktop session, and what it leaves in `$GUEST_OUT` comes back into `--out`, also when it fails. In the guest, `screencapture -x` and `osascript` (clicks and keys) already have Screen Recording and Accessibility, and may control System Events (`tell application "System Events"`; a run grants it in its clone). Scripting another app directly still raises a prompt, so drive it through System Events. `--grant` gives the same to the app's own driver (bundle id or path), in that clone only. For every copied `.app` and every granted path, macOS's "bypass the private window picker" alert is answered in advance; an app installed some other way still raises it.

## When to use it

Use `mac-guest` only for the few checks that need their own desktop: focus, keys, drag and first-start prompts. A guest takes 4 GB and four cores, so never start a run from `make check`, CI or a timer, and never use one for a timing.

## When a run starts

A run starts only when the machine has room, and one that cannot start now exits 75 and leaves nothing behind, so try later.

- Each Mac runs one guest at a time, held by a lock (`~/.cache/mac-guest.lock`) that `image build` and `image update` take too.
- Before the clone, the Mac needs normal memory pressure and at least 6 GiB of free, speculative, purgeable and file-backed memory (`vm_stat`).
- On the mini, a run puts itself into an ordinary factory test slot (`factory slot run --again --mac --name mac-guest`), not the Apple slot: the guest has its own Xcode, simulators, keychain and screen. A caller that already holds a slot (`FACTORY_SLOT_ACTIVE`, or `BASALT_APPLE_SLOT` for the Apple one) is not asked again. Without a slot in time, the run exits 75.
- On the mini a second run waits for the first (`MAC_GUEST_WAIT` seconds, default 2700, then exit 75), before it asks for its slot, so it holds no place while it waits. On the MacBook it exits 75 at once.
- On the MacBook, a run needs `run --macbook`, mains power and 10 minutes without input (`runner-mode status --json`; unreadable counts as no). A running steps VM alone is no refusal. Input or battery power during the run ends the guest and deletes it.

## When the display cannot be captured

A guest's `screencapture` can now and then fail with `could not create image from display` although it worked at boot (issue 13920). It was seen twice in about 15 MacBook runs and not reproduced in 11 instrumented ones, so the cause is unknown. A run looks again just before the command, and after it. Before the command it waits up to 60 s for the display to come back, then stops with exit 125 and runs nothing. One lost by the end is reported and the command's status is kept. Both print the guest's power assertions and recent capture log: keep those lines, they are the way to the cause. A failure that passes while the command runs shows only in the command's own output.

## The golden image

One stopped VM per Mac, `mac-golden` (4 cores, 4 GB, 1920x1080, about 31 GB), from `ghcr.io/cirruslabs/macos-tahoe-base` (System Integrity Protection off, passwordless sudo, automatic login). Make it once with `mac-guest image build` (about 25 GB to pull; the pulled base is pruned). `image update` applies the settings again: no notification banners, no sleep, ssh and screen sharing off. The base image's default password stays, unreachable: the only way in is the guest agent (`tart exec`).

## Limits

- No timing figure comes from a guest: a virtual GPU at 60 Hz, and a host that may be busy.
- A locked console works, a locked login keychain does not: Virtualization.framework refuses to start a macOS guest without it. A desktop session has it unlocked; an ssh session may need `security unlock-keychain login.keychain`.
- macOS allows two macOS guests at a time on one Mac; `mac-guest` starts one.
- Copy files in, do not share them: virtiofs (`--share`) shows an atomically replaced file as missing, so it is for data that does not change.
- Tart is source-available (FSL-1.1), tapped from `openai/tools` (the Brewfile; `make setup` trusts the tap).

Disk: the `~/.tart` row in `config/mini/disk-budget.yaml`. Test: `make mac-guest-test`.
