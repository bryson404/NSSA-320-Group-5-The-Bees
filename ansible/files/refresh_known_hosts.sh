#!/usr/bin/env bash
# refresh_known_hosts.sh <host> <known_hosts_file>
# Runs on the control node. A rebuilt Web VM keeps its static public IP but gets a NEW
# SSH host key, so OpenSSH/Ansible would abort with "host key verification failed".
# Replaces the stale entry only when the key actually changed (idempotent).
# Prints UNCHANGED or CHANGED. NOTE: trust-on-first-use; fine for the lab demo.
set -euo pipefail
host=${1:?host}; kh=${2:?known_hosts file}
mkdir -p "$(dirname "$kh")"; touch "$kh"; chmod 600 "$kh"

new=$(ssh-keyscan -T 10 -t ed25519 "$host" 2>/dev/null | awk '!/^#/ && NF>=3 {print $2, $3; exit}')
[[ -n $new ]] || { echo "ERROR: ssh-keyscan returned no ed25519 key for $host" >&2; exit 1; }

old=$( { ssh-keygen -F "$host" -f "$kh" 2>/dev/null || true; } | awk '!/^#/ && NF>=3 {print $2, $3}')
if printf '%s\n' "$old" | grep -Fxq -- "$new"; then echo "UNCHANGED"; exit 0; fi

ssh-keygen -R "$host" -f "$kh" >/dev/null 2>&1 || true
ssh-keyscan -T 10 -H -t ed25519 "$host" 2>/dev/null >> "$kh"
echo "CHANGED"
