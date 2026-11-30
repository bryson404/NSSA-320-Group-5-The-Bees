#!/usr/bin/env bash
# restore_extract.sh <layout|diff|apply> <archive.tar.gz> [root=/]
# Runs on the Web VM.
#   layout : refuse archives with anything outside var/www/html and etc/nginx,
#            absolute or ".." members (a bad backup must never write elsewhere)
#   diff   : exit 0 if <root> already matches the archive, 1 if it differs (idempotency)
#   apply  : extract preserving permissions and ownership
set -euo pipefail
mode=${1:?mode}; archive=${2:?archive}; root=${3:-/}
[[ -f $archive ]] || { echo "ERROR: $archive not found" >&2; exit 2; }
[[ -d $root    ]] || { echo "ERROR: root $root not a directory" >&2; exit 2; }

case $mode in
  layout)
    members=$(tar -tzf "$archive") || { echo "ERROR: archive unreadable" >&2; exit 2; }
    [[ -n $members ]] || { echo "ERROR: archive is empty" >&2; exit 2; }
    bad=$(printf '%s\n' "$members" | sed 's#^\./##' |
          grep -Ev '^(var/www/html|etc/nginx)(/|$)' || true)
    if [[ -n $bad ]]; then
      echo "ERROR: unexpected members in archive (showing up to 10):" >&2
      printf '%s\n' "$bad" | head -n 10 >&2; exit 3
    fi
    if printf '%s\n' "$members" | grep -Eq '(^|/)\.\.(/|$)'; then
      echo "ERROR: archive contains '..' path components" >&2; exit 3
    fi
    for r in var/www/html etc/nginx; do
      printf '%s\n' "$members" | sed 's#^\./##' | grep -Eq "^${r}(/|\$)" ||
        { echo "ERROR: archive has nothing under $r" >&2; exit 3; }
    done
    echo "LAYOUT_OK"
    ;;
  diff)
    if tar -dzf "$archive" -C "$root" >/tmp/restore_diff.$$ 2>&1; then
      rm -f /tmp/restore_diff.$$; echo "IN_SYNC"
    else
      rc=$?
      if [[ $rc -eq 1 ]]; then head -n 20 /tmp/restore_diff.$$; rm -f /tmp/restore_diff.$$; echo "DIFFERS"; exit 1; fi
      cat /tmp/restore_diff.$$ >&2; rm -f /tmp/restore_diff.$$; exit "$rc"
    fi
    ;;
  apply)
    tar -xzpf "$archive" -C "$root" --same-owner
    echo "RESTORED"
    ;;
  *) echo "ERROR: unknown mode $mode" >&2; exit 2 ;;
esac
