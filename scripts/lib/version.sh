#!/usr/bin/env bash
# version_older A B: true when version A is older than B. sort -V orders them numerically (0.1.9 before 0.1.23).
# A version ahead of a feed is no drift: Homebrew shipped tailscale 1.106.7 while pkgs.tailscale.com named 1.106.6.
version_older() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | /usr/bin/sort -V | /usr/bin/head -1)" == "$1" ]]
}
