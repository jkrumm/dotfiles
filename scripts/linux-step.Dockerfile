# syntax=docker/dockerfile:1
# The step image of `linux` (project.yaml steps): the factory's Ubuntu 24.04 step image needs python3 on top, which the
# Python suites of check-linux use (caddy-registry, backup-1password, hc-reap, herdr-core) and the base image lacks.
# No build context; the factory builds it on a step host with the bun of project.yaml.
FROM ubuntu:24.04
ARG BUN
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq make python3 shellcheck unzip \
 && rm -rf /var/lib/apt/lists/*
RUN case "$(uname -m)" in x86_64) arch=x64 ;; aarch64) arch=aarch64 ;; *) exit 1 ;; esac \
 && curl -fsSL -o /tmp/bun.zip "https://github.com/oven-sh/bun/releases/download/bun-v$BUN/bun-linux-$arch.zip" \
 && unzip -q /tmp/bun.zip -d /tmp && mv "/tmp/bun-linux-$arch/bun" /usr/local/bin/bun && ln -s bun /usr/local/bin/bunx \
 && rm -rf /tmp/bun.zip "/tmp/bun-linux-$arch"
