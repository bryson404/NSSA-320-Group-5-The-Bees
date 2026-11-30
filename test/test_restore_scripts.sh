#!/usr/bin/env bash
# Executes the real helper scripts used by restore.yml against fake archives in a temp dir.
# Needs: bash, tar, sha256sum, coreutils (run as root to test ownership; otherwise skipped).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; F="$HERE/../../ansible/files"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
P=0; X=0
ok()  { echo "  PASS  $1"; P=$((P+1)); }
bad() { echo "  FAIL  $1"; X=$((X+1)); }
expect() { local want=$1 desc=$2; shift 2; "$@" >"$T/out" 2>&1; local rc=$?; [[ $rc -eq $want ]] && ok "$desc" || { bad "$desc (rc=$rc, wanted $want)"; sed 's/^/        /' "$T/out"; }; }

# ---- build a fake "web VM" and an M4-style backup (root-relative paths, like tar -C /)
SRC="$T/websrc"; mkdir -p "$SRC/var/www/html/assets" "$SRC/etc/nginx/sites-enabled"
echo "<h1>NSSA 320 The Bees</h1>" > "$SRC/var/www/html/index.html"
echo "body{color:#333}"           > "$SRC/var/www/html/assets/site.css"
printf 'events{}\nhttp{server{listen 80;root /var/www/html;}}\n' > "$SRC/etc/nginx/nginx.conf"
chmod 640 "$SRC/etc/nginx/nginx.conf"
[[ $EUID -eq 0 ]] && chown -R 33:33 "$SRC/var/www/html"
BK="$T/backups"; mkdir -p "$BK"
A=backup_2026-11-29_0200.tar.gz
tar -czpf "$BK/$A" -C "$SRC" var/www/html etc/nginx
OLD=backup_2026-11-22_0200.tar.gz; cp "$BK/$A" "$BK/$OLD"
( cd "$BK" && sha256sum "$A" > manifest.sha256 )       # $OLD deliberately NOT in manifest

echo "== verify_archive.sh"
expect 0 "good archive verifies"                       "$F/verify_archive.sh" "$BK" "$A" manifest.sha256
tail -n1 "$T/out" | grep -q "^VERIFIED $A $(sha256sum "$BK/$A" | cut -d' ' -f1)$" && ok "prints VERIFIED <name> <sha256>" || bad "VERIFIED line wrong: $(tail -n1 "$T/out")"
expect 3 "archive missing from manifest is rejected"   "$F/verify_archive.sh" "$BK" "$OLD" manifest.sha256
expect 2 "nonexistent archive is rejected"             "$F/verify_archive.sh" "$BK" nope.tar.gz manifest.sha256
expect 2 "path traversal in archive name rejected"     "$F/verify_archive.sh" "$BK" ../x.tar.gz manifest.sha256
printf 'junk' >> "$BK/$A"
expect 4 "tampered archive fails checksum"             "$F/verify_archive.sh" "$BK" "$A" manifest.sha256
tar -czpf "$BK/$A" -C "$SRC" var/www/html etc/nginx
( cd "$BK" && sha256sum "$A" | sed 's/  / */' > manifest.sha256 )
expect 0 "manifest using binary marker ('hash *name') works" "$F/verify_archive.sh" "$BK" "$A" manifest.sha256
( cd "$BK" && { echo "$(printf 'a%.0s' {1..64})  gone_file.tar.gz"; sha256sum "$A"; } > manifest.sha256 )
expect 0 "stale entries for pruned files in manifest are ignored" "$F/verify_archive.sh" "$BK" "$A" manifest.sha256

echo "== restore_extract.sh layout"
expect 0 "valid layout accepted"                        "$F/restore_extract.sh" layout "$BK/$A"
mkdir -p "$T/evil/etc"; echo x > "$T/evil/etc/passwd"
tar -czf "$T/evil.tgz" -C "$T/evil" etc/passwd
expect 3 "archive writing /etc/passwd rejected"         "$F/restore_extract.sh" layout "$T/evil.tgz"
tar -czf "$T/evil2.tgz" -P --transform 's#^#/#' -C "$SRC" var/www/html etc/nginx 2>/dev/null
expect 3 "absolute-path members rejected"               "$F/restore_extract.sh" layout "$T/evil2.tgz"
mkdir -p "$T/sneak/var/www/html"; echo x > "$T/sneak/var/www/html/f"
tar -czf "$T/sneak.tgz" -C "$T/sneak" --transform 's#^#var/www/html/../../../#' var/www/html/f 2>/dev/null
expect 3 "'..' traversal rejected"                      "$F/restore_extract.sh" layout "$T/sneak.tgz"
tar -czf "$T/onlyweb.tgz" -C "$SRC" var/www/html
expect 3 "archive missing etc/nginx rejected"           "$F/restore_extract.sh" layout "$T/onlyweb.tgz"
tar -czf "$T/dotslash.tgz" -C "$SRC" ./var/www/html ./etc/nginx
expect 0 "./-prefixed members accepted"                 "$F/restore_extract.sh" layout "$T/dotslash.tgz"
echo "not a tar" > "$T/garbage.tgz"
expect 2 "garbage file rejected"                        "$F/restore_extract.sh" layout "$T/garbage.tgz"

echo "== restore_extract.sh diff/apply (fresh 'rebuilt VM' root)"
R="$T/newvm"; mkdir -p "$R/var/www/html" "$R/etc/nginx"
echo "<html>Welcome to nginx!</html>" > "$R/var/www/html/index.nginx-debian.html"
echo "default config" > "$R/etc/nginx/nginx.conf"
expect 1 "fresh VM reported as DIFFERING"               "$F/restore_extract.sh" diff "$BK/$A" "$R"
expect 0 "apply succeeds"                               "$F/restore_extract.sh" apply "$BK/$A" "$R"
expect 0 "after apply: IN_SYNC (idempotent, changed=0)" "$F/restore_extract.sh" diff "$BK/$A" "$R"
expect 0 "second apply is harmless"                     "$F/restore_extract.sh" apply "$BK/$A" "$R"
expect 0 "still IN_SYNC after re-apply"                 "$F/restore_extract.sh" diff "$BK/$A" "$R"
[[ "$(cat "$R/var/www/html/index.html")" == "<h1>NSSA 320 The Bees</h1>" ]] && ok "site content restored byte-for-byte" || bad "index.html content wrong"
grep -q 'listen 80' "$R/etc/nginx/nginx.conf" && ok "nginx.conf replaced by backed-up version" || bad "nginx.conf not restored"
[[ "$(stat -c %a "$R/etc/nginx/nginx.conf")" == 640 ]] && ok "file mode preserved (640)" || bad "mode not preserved"
if [[ $EUID -eq 0 ]]; then
  [[ "$(stat -c %u:%g "$R/var/www/html/index.html")" == 33:33 ]] && ok "ownership preserved (www-data 33:33)" || bad "ownership not preserved"
else echo "  SKIP  ownership check (not root)"; fi
echo tamper >> "$R/var/www/html/index.html"
expect 1 "drift after manual edit is detected"          "$F/restore_extract.sh" diff "$BK/$A" "$R"
rm "$R/var/www/html/assets/site.css"
expect 1 "deleted file is detected"                     "$F/restore_extract.sh" diff "$BK/$A" "$R"
expect 0 "apply repairs drift"                          "$F/restore_extract.sh" apply "$BK/$A" "$R"
expect 0 "repaired VM IN_SYNC"                          "$F/restore_extract.sh" diff "$BK/$A" "$R"

echo "== original-manifest check (what restore.yml / dr-test.sh run as sha256sum -c)"
( cd "$SRC" && find var/www/html etc/nginx -type f | LC_ALL=C sort | sed 's#^#/#' ) > "$T/files"
# build the manifest from the ORIGINAL tree using absolute paths pointing at the restored root
( cd "$SRC" && find var/www/html etc/nginx -type f | LC_ALL=C sort | xargs sha256sum ) > "$T/orig.manifest"
( cd "$R" && sha256sum -c --quiet "$T/orig.manifest" ) >"$T/out" 2>&1 && ok "restored tree matches ORIGINAL manifest (sha256sum -c)" || { bad "manifest mismatch"; cat "$T/out"; }
echo X >> "$R/var/www/html/index.html"
( cd "$R" && sha256sum -c --quiet "$T/orig.manifest" ) >"$T/out" 2>&1 && bad "NEGATIVE CONTROL: corruption not caught" || ok "negative control: corrupted file IS caught by sha256sum -c"

echo "== make_backup.sh (seed_backup.yml stand-in) produces an archive restore accepts"
MB="$T/mb"; mkdir -p "$MB"
"$F/make_backup.sh" "$MB" "$SRC" > "$T/out" 2>&1; rc=$?
read -r tag name sum < <(tail -n1 "$T/out")
[[ $rc -eq 0 && $tag == CREATED && -f $MB/$name && $sum == "$(sha256sum "$MB/$name" | cut -d' ' -f1)" ]] && ok "creates backup_*.tar.gz and reports its sha256" || bad "make_backup output: $(cat "$T/out")"
[[ $name == backup_*.tar.gz ]] && ok "name matches restore glob backup_*.tar.gz" || bad "bad name $name"
expect 0 "its layout passes restore's layout check" "$F/restore_extract.sh" layout "$MB/$name"
echo "$sum  $name" > "$MB/manifest.sha256"
expect 0 "manifest line in seed_backup.yml's format verifies" "$F/verify_archive.sh" "$MB" "$name" manifest.sha256
R2="$T/vm2"; mkdir -p "$R2"; "$F/restore_extract.sh" apply "$MB/$name" "$R2" >/dev/null
diff -r "$SRC/var/www/html" "$R2/var/www/html" >/dev/null && diff -r "$SRC/etc/nginx" "$R2/etc/nginx" >/dev/null && ok "backup -> restore round trip is identical" || bad "round trip differs"

echo "== refresh_known_hosts.sh (stubbed ssh-keyscan/ssh-keygen)"
S="$T/stubs"; mkdir -p "$S"
cat > "$S/ssh-keyscan" <<'STUB'
#!/usr/bin/env bash
host=${@: -1}; [[ -n ${STUB_NOKEY:-} ]] && exit 0
echo "# $host:22 SSH-2.0-OpenSSH"; echo "$host ssh-ed25519 ${STUB_KEY:-AAAAKEY1}"
STUB
cat > "$S/ssh-keygen" <<'STUB'
#!/usr/bin/env bash
# minimal -F / -R over plain-text known_hosts
while getopts "F:R:f:" o; do case $o in F) mode=F; host=$OPTARG;; R) mode=R; host=$OPTARG;; f) kh=$OPTARG;; esac; done
if [[ $mode == F ]]; then l=$(grep -n "^$host " "$kh" | head -1) || exit 1; [[ -n $l ]] || exit 1
  echo "# Host $host found: line ${l%%:*}"; echo "${l#*:}"; else sed -i "/^$host /d" "$kh"; fi
STUB
chmod +x "$S"/*
KH="$T/known_hosts"
r() { PATH="$S:$PATH" "$F/refresh_known_hosts.sh" 203.0.113.10 "$KH"; }
r >"$T/out"; [[ "$(cat "$T/out")" == CHANGED ]] && ok "first contact adds entry (CHANGED)" || bad "first contact: $(cat "$T/out")"
r >"$T/out"; [[ "$(cat "$T/out")" == UNCHANGED ]] && ok "same key again -> UNCHANGED (idempotent)" || bad "rerun: $(cat "$T/out")"
STUB_KEY=AAAAKEY2 r >"$T/out"; [[ "$(cat "$T/out")" == CHANGED ]] && ok "rebuilt VM (new key) -> CHANGED" || bad "new key: $(cat "$T/out")"
[[ $(grep -c '^203.0.113.10 ' "$KH") -eq 1 && $(grep -c AAAAKEY2 "$KH") -eq 1 && $(grep -c AAAAKEY1 "$KH") -eq 0 ]] && ok "stale key removed, new key present, one entry" || bad "known_hosts wrong: $(cat "$KH")"
echo "198.51.100.7 ssh-ed25519 OTHER" >> "$KH"; STUB_KEY=AAAAKEY3 r >/dev/null
grep -q '^198.51.100.7 ' "$KH" && ok "other hosts' entries left alone" || bad "clobbered unrelated entry"
STUB_NOKEY=1 expect 1 "unreachable host (no key) fails loudly" env PATH="$S:$PATH" STUB_NOKEY=1 "$F/refresh_known_hosts.sh" 203.0.113.10 "$KH"

echo; echo "passed=$P failed=$X"; [[ $X -eq 0 ]]
