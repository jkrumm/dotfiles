# mac-guest: GUI checks of native apps in a throwaway macOS guest

A native app is checked in a fresh macOS VM, not on the host's screen: the guest has its own desktop session, so the host's console can be locked, and no lock setting or permission of the host changes. It works the same on the mini and the MacBook. `mac-guest --help` lists the verbs.

```sh
mac-guest run --copy build/My.app --copy scripts/ui.sh --grant com.example.myapp-driver --out .frames myapp -- bash ui.sh
```

Every `--copy` lands in the guest's `~/work`, the command runs there in the desktop session, and what it leaves in `$GUEST_OUT` comes back into `--out`, also when it fails. In the guest, `screencapture -x` and `osascript` (clicks and keys) already have Screen Recording and Accessibility; `--grant` gives the same to the app's own driver (bundle id or path), in that clone only. For every copied `.app` and every granted path, macOS's "bypass the private window picker" alert is answered in advance; an app installed some other way still raises it.

## The golden image

One stopped VM per Mac, `mac-golden` (4 cores, 4 GB, 1920x1080, about 31 GB), from `ghcr.io/cirruslabs/macos-tahoe-base` (System Integrity Protection off, passwordless sudo, automatic login). Make it once with `mac-guest image build` (about 25 GB to pull; the pulled base is pruned). `image update` applies the settings again: no notification banners, no sleep, ssh and screen sharing off. The base image's default password stays, unreachable: the only way in is the guest agent (`tart exec`).

## Limits

- No timing figure comes from a guest: a virtual GPU at 60 Hz, and a host that may be busy.
- A locked console works, a locked login keychain does not: Virtualization.framework refuses to start a macOS guest without it. A desktop session has it unlocked; an ssh session may need `security unlock-keychain login.keychain`.
- macOS allows two macOS guests at a time on one Mac. Each takes 4 GB.
- Copy files in, do not share them: virtiofs (`--share`) shows an atomically replaced file as missing, so it is for data that does not change.
- Tart is source-available (FSL-1.1), tapped from `openai/tools` (the Brewfile; `make setup` trusts the tap).

Disk: the `~/.tart` row in `config/mini/disk-budget.yaml`. Test: `make mac-guest-test`.
