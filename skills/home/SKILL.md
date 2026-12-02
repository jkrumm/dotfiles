---
name: home
allowed-tools: Bash(home --help *)
description: Control the TVs, soundbars and Spotify speakers, and diagnose Apple Home (HomeKit) via the home CLI on the mini. Use for TV, Fernseher, YouTube, Jellyfin, soundbar, volume, "mach den Fernseher an/aus", music on Mine or Oben, a scene ("Chill", "Gute Nacht"), lights on/off, a room (Wohnzimmer, Schlafzimmer, Bad, Flur), motion sensors, Hue, Eve, Meross, accessories that show "No Response". For the router use `router`; for the internet line's history use the Argo Line page.
---

# Home — Apple Home via HomeClaw, TVs and audio

home (repo `~/SourceRoot/home`, `make install` → `~/.local/bin/home`) wraps
`homeclaw-cli`. On the mini it runs locally; elsewhere it SSHes to the mini.
JSON when piped, human output on a TTY.

Verbs, live from the CLI (if you see the command and not its output, run it):

!`home --help 2>&1 || echo "home is not on this machine"`

The status verb is climate and presence, doctor is device health ("is something broken"). Start with `home device-map` (rooms, semantic types, aliases) before addressing an accessory by name; `home list`, `get`, `set`,
`search`, `events` and `automations` pass through to `homeclaw-cli` (`home help <subcommand>` for its flags). `home set` takes
`power`, `brightness 0-100`, `color_temperature` or `target_temperature`; `--dry-run` validates without actuating.

## Rules

- **Names are ambiguous.** Several rooms reuse names (`Bett`, `Esstisch`,
  `Küche`, `Schreibtisch` exist twice). Resolve via `home device-map` or
  `home list --room …` and use the accessory id when a name matches twice.
- **Ask before** anything the owner didn't request: deleting scenes,
  removing accessories, editing or disabling automations. Use `--dry-run`
  first and show the result.
- A read that touches an unreachable accessory fails with `live refresh
  failed`; retry with `--no-refresh` for last-known values.
- `home: HomeClaw unreachable` means the HomeClaw app on the mini is not
  running or the GUI session logged out — say so; don't retry-loop.

## TV and audio: `home tv`, `home audio`

Two TV rooms: **unten** (Samsung via Apple TV, LG SJ3 soundbar) and **oben** (Sony TV, Google TV box, Ultimea soundbar).
One `home tv` call runs the whole multi-device sequence; never drive IR codes, key presses or the box by hand.
`home tv status` is TV state; `home status` is climate and presence.

Verbs (`home tv` with no arguments prints them):

- `home tv status [room]`
- `home tv <room> on [youtube|jellyfin]`, `home tv <room> off`, `home tv off` (every room, unten then oben)
- `home tv <room> app <youtube|jellyfin>`, `home tv <room> open <url>`
- `home tv <room> volume up [n]|down [n]|mute`; an absolute `<0-15>` works on oben only
- `home tv <room> key <name>...`, `home tv <room> ir <code>...`
- `home tv learn <room> <name>`, `home tv devices`, and its `--discover` flag

Rules:

- Each command prints one JSON object (`ok`, `steps`, `state`). Exit 0 ok, 1 a step failed, 2 usage.
- An `on` or `off` takes 20 to 40 s. Never run two for the same room at once: the room lock answers `busy`.
- Unsure what it will do? `--dry-run` on any actuating command lists the steps without touching a device.
- When a step failed, report that step's `detail` and stop. Do not improvise IR codes or key presses.
- `learn` arms the room's IR unit for 90 s. `devices --discover` only when a host stopped answering: hosts are never rediscovered implicitly.

Music, `home audio`: plays on the Spotify device **Mine** (downstairs) or **Oben** (upstairs), whichever played last.
Verbs `now|play|pause|toggle|next|prev|volume <n|+n|-n>|take [alias]|release|speaker [alias]`, JSON out.
`take [alias]` moves playback to that device; `speaker [alias]` picks which soundbar the mini connects (`unten` or `oben`) and drops the other, also mid-stream.

Sequence internals, the why of each step and the unverified parts: home repo `docs/av.md`.

## Diagnosing "No Response"

1. `home doctor` — which accessories, which brand, bridged or not.
2. Classify: several brands → network/hub; one brand → that vendor's
   credentials/bridge; one device → device, battery, range.
3. Wi-Fi accessories (Meross, Leedarson/Wi-Fi bulbs) after the router swap:
   wrong SSID/password/security or steered to 5 GHz. Check the device is
   associated with `router` (`routerctl clients`); re-provision on the
   2.4 GHz network.
4. Thread accessories (Eve) don't store Wi-Fi credentials: power-cycle 5 min,
   wait 10, check the Apple TV is the hub (Home → Home Hubs & Bridges).
5. Bridged (via Philips Hue Bridge): the bulb is unpowered or removed from
   the Hue app — fix in the Hue app, not in Apple Home.

Full playbook with sources: `~/SourceRoot/home/docs/research/2026-11-02-no-response-after-router-swap.md`.
