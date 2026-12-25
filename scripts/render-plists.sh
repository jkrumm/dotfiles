#!/usr/bin/env bash
# render-plists.sh <label>...   render $PLIST_DIR/<label>.plist.template into $LAUNCHAGENTS and load what changed
# render-plists.sh --off <label>  exit 0 when the label is switched off on purpose (for callers that load on their own)
#
# Env: LAUNCHAGENTS and JOBRUN_STATE_DIR; PLIST_DIR and DOTFILES_DIR for the render.
# A failed render, lint or move leaves the installed plist alone and exits 1. `launchctl print` is the proof of a
# load: `launchctl load` exits 0 on many failures. Switched off on purpose stays off and is no failure: a label
# launchd has disabled, or one not loaded with a retired marker and its unchanged plist in place.
set -u

gui="gui/$(id -u)"

loaded() { launchctl print "$gui/$1" >/dev/null 2>&1; }
disabled() { launchctl print-disabled "$gui" 2>/dev/null | grep -qE "\"${1//./\\.}\" => (disabled|true)"; }
retired() { [ -f "$JOBRUN_STATE_DIR/$1.retired" ] && [ -f "$LAUNCHAGENTS/$1.plist" ] && ! loaded "$1"; }

if [ "${1:-}" = "--off" ]; then
	disabled "$2" || retired "$2"
	exit
fi

fail() { rm -f "$tmp"; echo "    ✗ $label: $1"; exit 1; }

for label in "$@"; do
	src="$PLIST_DIR/$label.plist.template"
	dst="$LAUNCHAGENTS/$label.plist"
	tmp="$(mktemp)" || exit 1
	sed -e "s|__HOME__|$HOME|g" -e "s|__DOTFILES_DIR__|$DOTFILES_DIR|g" "$src" >"$tmp" || fail "cannot render $src"
	plutil -lint "$tmp" >/dev/null || fail "the rendered plist is invalid"
	if disabled "$label"; then
		rm -f "$tmp"; echo "    · $label (disabled in launchd, left off)"; continue
	fi
	if cmp -s "$tmp" "$dst"; then
		if loaded "$label"; then rm -f "$tmp"; echo "    · $label (up to date)"; continue; fi
		if retired "$label"; then rm -f "$tmp"; echo "    · $label (retired, left off)"; continue; fi
	fi
	# Unload before the move: a job that stays loaded keeps the old definition, so the plist stays for the next run.
	launchctl unload "$dst" >/dev/null 2>&1 || true
	if loaded "$label"; then
		launchctl bootout "$gui/$label" >/dev/null 2>&1 || true
		for _ in $(seq 40); do loaded "$label" || break; sleep 0.25; done
		loaded "$label" && fail "did not unload, its plist is unchanged"
	fi
	mv "$tmp" "$dst" || fail "cannot write $dst"
	launchctl load "$dst" || true
	loaded "$label" || fail "did not load (launchctl print does not find it)"
	echo "    ✓ $label (installed + loaded)"
done
