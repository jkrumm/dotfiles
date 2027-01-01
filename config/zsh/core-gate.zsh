# core-gate.zsh — on the mini, an SSH-dialled `herdr-core connect` may join a core, never start one.
# `connect` starts a core when none answers, and one born under sshd has no keychain (a stray, herdr-core #12):
# after a reboot the MacBook's link beat launchd to it. Refused here, the link dials again by itself.
# Sourced from ~/.zshenv, the one file `ssh host <cmd>` reads (make setup). Details: docs/herdr-core.md §Strays.
if [[ -n ${SSH_CONNECTION:-} && ${ZSH_EXECUTION_STRING:-} == (*herdr-core*connect*|(|*[ /])hc connect*) ]]; then
  () {
    local backend marker="${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend" lib="${1:h:h:h}/scripts/lib/core-up.sh"
    [[ -r $marker ]] && read -r backend < $marker
    # Only the dev host; with the definition of "answers" missing, let the dial through.
    [[ $backend == cache ]] || return 0
    [[ -r $lib ]] || { print -u2 "herdr-core: core gate cannot read $lib, dial let through"; return 0 }
    /bin/bash -c '. "$1" && core_socket_answers' _ $lib && return 0
    print -u2 "herdr-core: no core answers on this mini and an SSH login must not start one. This link retries by itself. If it stays down: ssh <this mini> 'launchctl kickstart gui/$(id -u)/com.jkrumm.herdr-core'"
    exit 75
  } ${${(%):-%x}:A}
fi
