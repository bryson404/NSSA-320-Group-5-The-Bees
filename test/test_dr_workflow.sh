#!/usr/bin/env bash
# Runs the REAL scripts/dr-test.sh against stub terraform/ansible-playbook/ssh/curl that simulate a VM
# lifecycle (up -> destroyed -> rebuilt-empty -> restored). Verifies ordering, guards and failure detection.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
P=0; X=0
ok()  { echo "  PASS  $1"; P=$((P+1)); }
bad() { echo "  FAIL  $1"; X=$((X+1)); }
WEB=203.0.113.10; BAK=203.0.113.20

# ---------- inventory rendered from the REAL compute.tf provisioner ----------
mkdir -p "$T/ansible/files" "$T/home/.ssh"
export INV="$T/ansible/inventory.yml"
python3 - "$REPO/terraform/compute.tf" "$T/render.sh" "$INV" "$WEB" "$BAK" <<'PY'
import re,sys
src=open(sys.argv[1]).read(); out,inv,web,bak=sys.argv[2:6]
body=re.search(r'<<-EOT\n(.*?)\n\s*EOT', src, re.S).group(1)
subs={'var.inventory_path':inv,'var.admin_username':'azureuser','azurerm_public_ip.web_pip.ip_address':web,
 'azurerm_network_interface.web_nic.private_ip_address':'10.0.1.10','azurerm_public_ip.backup_pip.ip_address':bak,
 'azurerm_network_interface.backup_nic.private_ip_address':'10.0.2.10'}
for k,v in subs.items(): body=body.replace('${'+k+'}',v)
assert '${' not in body, 'unsubstituted terraform interpolation: '+body
lines=body.split('\n'); ind=min(len(l)-len(l.lstrip()) for l in lines if l.strip())
open(out,'w').write('\n'.join(l[ind:] for l in lines)+'\n')
PY
export WEB BAK
bash "$T/render.sh" && [[ -s $INV ]] && ok "rendered inventory.yml from real compute.tf heredoc" || bad "could not render inventory"
python3 -c "import yaml,sys; d=yaml.safe_load(open('$INV')); assert d['all']['children']['webservers']['hosts']['vm-web-prod']['ansible_host']=='$WEB'" \
  && ok "generated inventory is valid YAML with webservers/backupservers groups" || bad "inventory YAML wrong"
cp "$REPO/ansible/files/refresh_known_hosts.sh" "$T/ansible/files/"; echo "- hosts: all" > "$T/ansible/restore.yml"; echo "- hosts: all" > "$T/ansible/seed_backup.yml"

# ---------- stubs ----------
B="$T/bin"; mkdir -p "$B"
cat > "$B/terraform" <<'STUB'
#!/usr/bin/env bash
echo "terraform $*" >> "$SIM/calls.log"; a=("$@"); [[ ${a[0]} == -chdir=* ]] && a=("${a[@]:1}")
case ${a[0]} in
 plan) if [[ " ${a[*]} " == *" -destroy "* ]]; then
         out=""; for x in "${a[@]}"; do [[ $x == -out=* ]] && out=${x#-out=}; done
         extra=""; [[ ${SIM_PLAN_EXTRA:-} == backup ]] && extra=',{"address":"azurerm_linux_virtual_machine.backup_vm","change":{"actions":["delete"]}}'
         [[ ${SIM_PLAN_EXTRA:-} == nic ]] && extra=',{"address":"azurerm_network_interface.web_nic","change":{"actions":["delete"]}}'
         echo '{"resource_changes":[{"address":"azurerm_linux_virtual_machine.web_vm","change":{"actions":["delete"]}},{"address":"null_resource.generate_ansible_inventory","change":{"actions":["delete"]}}'"$extra"']}' > "$out"
       else exit "${SIM_TF_PLAN_RC:-0}"; fi;;
 show) cat "${a[2]}";;
 apply) if [[ " ${a[*]} " == *" -auto-approve "* ]]; then touch "$SIM/web_up"; rm -f "$SIM/restored"
          [[ -z ${SIM_SAME_ID:-} ]] && echo "id-$RANDOM-new" > "$SIM/web_id"
        else rm -f "$SIM/web_up" "$SIM/original_live"; echo destroyed >> "$SIM/calls.log"
          [[ -n ${SIM_BACKUP_REBOOT:-} ]] && echo boot-changed > "$SIM/backup_boot"
          [[ -n ${SIM_ARCHIVE_CHANGE:-} ]] && echo changedsum > "$SIM/arch_sum"; fi;;
esac; exit 0
STUB
cat > "$B/ansible-playbook" <<'STUB'
#!/usr/bin/env bash
echo "ansible-playbook $*" >> "$SIM/calls.log"
if [[ " $* " == *" site.yml "* || " $* " == *" seed_backup.yml "* ]]; then [[ -n ${SIM_SEED_FAIL:-} && " $* " == *" seed_backup.yml "* ]] && exit 2; echo "vm-web-prod : ok=5 changed=0 unreachable=0 failed=0"; exit 0; fi
[[ -f $SIM/web_up ]] || { echo "UNREACHABLE"; exit 4; }
[[ -n ${SIM_RESTORE_FAIL:-} ]] && { echo "vm-web-prod : ok=3 changed=0 unreachable=0 failed=1"; exit 2; }
if [[ ! -f $SIM/restored ]]; then [[ -z ${SIM_NO_EFFECT:-} ]] && touch "$SIM/restored"; n=4; else n=${SIM_RERUN_CHANGED:-0}; fi
echo "vm-web-prod : ok=14 changed=$n unreachable=0 failed=0"; exit 0
STUB
cat > "$B/curl" <<'STUB'
#!/usr/bin/env bash
live=0; [[ -f $SIM/original_live || -f $SIM/restored ]] && live=1
[[ $live -eq 1 && -f $SIM/web_up || -f $SIM/original_live ]] || { [[ " $* " == *" -w "* ]] && printf 000; exit 7; }
code=200; [[ -f $SIM/restored && -n ${SIM_HTTP_BAD:-} ]] && code=503
[[ " $* " == *" -w "* ]] && printf '%s' "$code" || echo "HTTP/1.1 $code OK"; exit 0
STUB
cat > "$B/ssh" <<'STUB'
#!/usr/bin/env bash
cmd="${@: -1}"; host=web; [[ " $* " == *"$BAK"* ]] && host=backup
echo "ssh[$host] $cmd" >> "$SIM/calls.log"
if [[ $host == web ]]; then
  [[ -f $SIM/web_up || -f $SIM/original_live ]] || exit 255
  case $cmd in
   true) exit 0;; 'cat /etc/machine-id') cat "$SIM/web_id";; 'date +%s') date +%s;;
   *backup-now*) exit 0;;
   *"find /var/www/html"*) printf '%s  /var/www/html/index.html\n%s  /etc/nginx/nginx.conf\n' $(printf 'a%.0s' {1..64}) $(printf 'b%.0s' {1..64});;
   *"sha256sum -c"*) cat >/dev/null
        if [[ -f $SIM/restored && -z ${SIM_CORRUPT:-} ]]; then echo "/var/www/html/index.html: OK"; echo "/etc/nginx/nginx.conf: OK"
        else echo "/var/www/html/index.html: FAILED"; echo "sha256sum: WARNING: 1 computed checksum did NOT match" >&2; exit 1; fi;;
   *) echo "unhandled web cmd: $cmd" >&2; exit 99;;
  esac
else
  case $cmd in
   true) exit 0;; *boot_id*) cat "$SIM/backup_boot";;
   ls*) echo /var/backups/website/backup_2026-11-29_0200.tar.gz;;
   *"sha256sum /var"*) echo "$(cat "$SIM/arch_sum")  /var/backups/website/backup_2026-11-29_0200.tar.gz";;
   stat*) echo $(( $(date +%s) + ${SIM_ARCHIVE_OFFSET:-30} ));;
   *) echo "unhandled backup cmd: $cmd" >&2; exit 99;;
  esac
fi
STUB
cat > "$B/ssh-keyscan" <<'STUB'
#!/usr/bin/env bash
echo "${@: -1} ssh-ed25519 AAAANEWKEY"
STUB
cat > "$B/ssh-keygen" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$B"/*

run() {  # run <name> [env assignments...] -- [dr-test args]
  local name=$1; shift; local envs=(); while [[ $1 != -- ]]; do envs+=("$1"); shift; done; shift
  export SIM="$T/sim_$name"; rm -rf "$SIM"; mkdir -p "$SIM"
  touch "$SIM/web_up" "$SIM/original_live"; echo id-original > "$SIM/web_id"; echo boot-1 > "$SIM/backup_boot"; echo origsum > "$SIM/arch_sum"
  env "${envs[@]}" SIM="$SIM" HOME="$T/home" PATH="$B:$PATH" INV="$INV" BAK="$BAK" \
      ANSIBLE_DIR="$T/ansible" INVENTORY="$INV" TF_DIR="$T/tf" LOG_DIR="$T/log_$name" SSH_KEY=/dev/null \
      "$REPO/scripts/dr-test.sh" "$@" > "$T/run_$name.out" 2>&1
  RC=$?; OUT="$T/run_$name.out"; CALLS="$SIM/calls.log"
}
has()  { grep -Fq -- "$1" "${2:-$OUT}"; }
line() { grep -nF -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
assert_fail_with() { [[ $RC -ne 0 ]] && has "$1" && ok "$2" || { bad "$2 (rc=$RC)"; tail -n 15 "$OUT" | sed 's/^/        /'; }; }

echo "== 1. happy path"
run happy BACKUP_CMD=/usr/local/bin/backup-now.sh -- --yes --run-backup
[[ $RC -eq 0 ]] && has "RESULT: ALL CHECKS PASSED" && ok "full drill exits 0 and reports ALL CHECKS PASSED" || { bad "happy path failed rc=$RC"; tail -n 30 "$OUT"; }
a=$(line "terraform -chdir=$T/tf plan -destroy -target=azurerm_linux_virtual_machine.web_vm"); b=$(line "destroyed"); c=$(line "apply -input=false -auto-approve"); d=$(line "restore.yml")
[[ -n $a && -n $b && -n $c && -n $d && $a -lt $b && $b -lt $c && $c -lt $d ]] && ok "order: plan-destroy -> apply destroy -> rebuild apply -> restore.yml" || bad "wrong call order ($a $b $c $d)"
[[ $(grep -c 'restore.yml' "$CALLS") -eq 2 ]] && ok "restore.yml executed twice (restore + idempotency rerun)" || bad "restore.yml run count != 2"
grep -q 'restore.yml.*restore_backup_file=backup_2026-11-29_0200.tar.gz' "$CALLS" && ok "pinned the pre-teardown archive (not 'newest', which could be a post-rebuild empty backup)" || bad "archive not pinned"
grep -q "restore_content_manifest=$T/log_happy/manifest.sha256" "$CALLS" && ok "original manifest passed to restore.yml" || bad "manifest not passed"
! grep -Eq 'terraform .*(^| )destroy( |$)' "$CALLS" && ok "never ran bare 'terraform destroy' (only targeted plan/apply)" || bad "bare destroy used"
[[ -s $T/log_happy/manifest.sha256 && -s $T/log_happy/dr-test.log && -s $T/log_happy/sha256-check.txt && -s $T/log_happy/restore-rerun.log ]] && ok "evidence files written (manifest, log, sha256-check, rerun log)" || bad "evidence files missing"
has "backup-now.sh" "$CALLS" && ok "--run-backup invoked BACKUP_CMD on the Web VM" || bad "backup cmd not run"
has "terraform -chdir=$T/tf apply -input=false -auto-approve" "$CALLS" && ok "inventory parsed correctly from compute.tf output (web IP $WEB)" || bad "terraform rebuild missing"
grep -q "203.0.113.10" "$OUT" && grep -q "web=203.0.113.10 backup=203.0.113.20" "$OUT" && ok "IPs read from generated inventory.yml" || bad "IP parsing"

echo "== 2. safety guards (must stop BEFORE destroying anything)"
run noyes -- ; [[ $RC -eq 2 && ! -e $CALLS ]] && ok "refuses to run without --yes; touched nothing" || bad "ran without --yes (rc=$RC)"
run guard SIM_PLAN_EXTRA=backup -- --yes
assert_fail_with "unexpected deletions: azurerm_linux_virtual_machine.backup_vm" "destroy plan that includes Backup VM is rejected"
! grep -q '^destroyed' "$CALLS" && ok "…and the destroy plan was never applied" || bad "destroy applied despite guard"
run guard2 SIM_PLAN_EXTRA=nic -- --yes
assert_fail_with "unexpected deletions: azurerm_network_interface.web_nic" "plan deleting the NIC (would lose static IP binding) is rejected"
mv "$T/ansible/seed_backup.yml" "$T/seed.bak"; run nobkcmd -- --yes --run-backup; mv "$T/seed.bak" "$T/ansible/seed_backup.yml"
assert_fail_with "BACKUP_CMD" "--run-backup without BACKUP_CMD aborts before teardown"; ! grep -q '^destroyed' "$CALLS" && ok "…nothing destroyed" || bad "destroyed"
export SIM="$T/sim_down2"; rm -rf "$SIM"; mkdir -p "$SIM"; echo id > "$SIM/web_id"; echo b > "$SIM/backup_boot"; echo s > "$SIM/arch_sum"
env SIM="$SIM" HOME="$T/home" PATH="$B:$PATH" INV="$INV" BAK="$BAK" ANSIBLE_DIR="$T/ansible" INVENTORY="$INV" TF_DIR="$T/tf" LOG_DIR="$T/log_down2" SSH_KEY=/dev/null "$REPO/scripts/dr-test.sh" --yes >"$T/run_down2.out" 2>&1; RC=$?; OUT="$T/run_down2.out"; CALLS="$SIM/calls.log"
assert_fail_with "baseline: Web VM is not serving HTTP 200" "Web VM already down at baseline -> abort, don't start a drill"

run seed -- --yes --run-backup
[[ $RC -eq 0 ]] && grep -q 'seed_backup.yml' "$CALLS" && has "stand-in until M4" && ok "--run-backup without BACKUP_CMD uses seed_backup.yml" || bad "seed_backup not used"
s1=$(line "seed_backup.yml"); d1=$(line "destroyed"); [[ -n $s1 && $s1 -lt $d1 ]] && ok "fresh backup taken BEFORE teardown" || bad "seed after destroy?"
run seedfail SIM_SEED_FAIL=1 -- --yes --run-backup
assert_fail_with "seed_backup.yml failed" "failed backup aborts before teardown"; ! grep -q '^destroyed' "$CALLS" && ok "…nothing destroyed" || bad "destroyed"

echo "== 3. failure detection (the drill must go RED when recovery is wrong)"
run rfail SIM_RESTORE_FAIL=1 -- --yes;      assert_fail_with "RESULT: FAILED" "restore.yml failure -> drill fails"
run corrupt SIM_CORRUPT=1 -- --yes;         assert_fail_with "sha256sum -c reported mismatches" "restored data not matching manifest -> FAIL"
run http503 SIM_HTTP_BAD=1 -- --yes;        assert_fail_with "Web VM not serving HTTP 200 after restore" "HTTP 503 after restore -> FAIL"
run sameid SIM_SAME_ID=1 -- --yes;          assert_fail_with "machine-id unchanged" "VM not actually rebuilt -> FAIL"
run bkreboot SIM_BACKUP_REBOOT=1 -- --yes;  assert_fail_with "Backup VM changed during the drill" "Backup VM rebooted/recreated -> FAIL"
run archchg SIM_ARCHIVE_CHANGE=1 -- --yes;  assert_fail_with "Backup VM changed during the drill" "backup archive altered -> FAIL"
run nonidem SIM_RERUN_CHANGED=2 -- --yes;   assert_fail_with "not idempotent" "re-run with changed>0 -> FAIL"
run drift SIM_TF_PLAN_RC=2 -- --yes;        assert_fail_with "terraform plan shows drift" "terraform drift after rebuild -> FAIL"
run noeffect SIM_NO_EFFECT=1 -- --yes;      assert_fail_with "sha256sum -c reported mismatches" "restore that silently does nothing -> caught by checksums"

echo "== 4. warnings / options"
run stale SIM_ARCHIVE_OFFSET=-500 -- --yes
[[ $RC -eq 0 ]] && has "WARN: newest backup is older than the manifest" && ok "stale backup warns but lets checksum validation decide" || bad "stale warning"
run site -- --yes; touch "$T/ansible/site.yml"; run site -- --yes
has "site.yml" "$CALLS" && ok "site.yml runs between rebuild and restore when present" || bad "site.yml not run"
s=$(line "site.yml"); r=$(line "restore.yml"); [[ $s -lt $r ]] && ok "site.yml ordered before restore.yml" || bad "site/restore order"
run skipsite -- --yes --skip-site; ! has "site.yml" "$CALLS" && ok "--skip-site skips it" || bad "--skip-site ignored"
rm -f "$T/ansible/site.yml"

echo; echo "passed=$P failed=$X"; [[ $X -eq 0 ]]
