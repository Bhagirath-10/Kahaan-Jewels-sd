#!/usr/bin/env bash
# Writes the SSH key and a "server" host entry from environment variables
# (SSH_KEY, KNOWN_HOSTS, HOST, USER_, PORT). Used by the workflows.
set -euo pipefail
install -m 700 -d ~/.ssh
printf '%s\n' "$SSH_KEY" > ~/.ssh/id_deploy && chmod 600 ~/.ssh/id_deploy
if [ -n "${KNOWN_HOSTS:-}" ]; then printf '%s\n' "$KNOWN_HOSTS" > ~/.ssh/known_hosts; CHECK=yes
else CHECK=accept-new; fi
printf 'Host server\n  HostName %s\n  User %s\n  Port %s\n  IdentityFile ~/.ssh/id_deploy\n  BatchMode yes\n  StrictHostKeyChecking %s\n  ConnectTimeout 20\n  ServerAliveInterval 30\n' \
  "$HOST" "$USER_" "${PORT:-22}" "$CHECK" > ~/.ssh/config
