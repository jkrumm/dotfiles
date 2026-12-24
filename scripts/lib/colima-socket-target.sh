#!/usr/bin/env bash
# colima_socket_target <home> — where /var/run/docker.sock points on the machine that owns <home>. The dev host
# (secrets backend "cache") runs the docker activator, whose front socket a Colima start never removes; elsewhere
# there is no activator and Colima's own socket is the only one. bash 3.2.
colima_socket_target() {
  if [ "$(tr -d '[:space:]' 2>/dev/null < "$1/.config/secrets/backend")" = cache ]; then
    echo "$1/.colima/docker-front.sock"
  else
    echo "$1/.colima/default/docker.sock"
  fi
}
