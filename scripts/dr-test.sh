#!/usr/bin/env bash
# dr-test.sh - M5 disaster-recovery drill: destroy vm-web-prod, rebuild it, restore it
# from vm-backup-prod, and prove the result. DESTRUCTIVE to the Web VM (by design).
#
#   scripts/dr-test.sh --yes [--run-backup] [--skip-site]
#
#   --yes         required; confirms you want the Web VM destroyed
#   --run-backup  take a fresh backup first: runs $BACKUP_CMD on the Web VM, else ansible/seed_backup.yml
#   --skip-site   do not run ansible/site.yml between rebuild and restore
#
# Env overrides: SSH_KEY, TF_DIR, ANSIBLE_DIR, INVENTORY, LOG_DIR, BACKUP_DIR_REMOTE, BACKUP_CMD, RG_NAME
# Evidence (logs, original manifest, checksum report) is written to docs/validation/<timestamp>/.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${TF_DIR:-$ROOT/terraform}"
ANSIBLE_DIR="${ANSIBLE_DIR:-$ROOT/ansible}"
INVENTORY="${INVENTORY:-$ANSIBLE_DIR/inventory.yml}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
BACKUP_DIR_REMOTE="${BACKUP_DIR_REMOTE:-/var/backups/website}"
BACKUP_CMD="${BACKUP_CMD:-}"
RG_NAME="${RG_NAME:-rg-nssa320-backup-demo}"
WEB_TARGET="azurerm_linux_virtual_machine.web_vm"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="$(realpath -m "${LOG_DIR:-$ROOT/docs/validation/$RUN_ID}")"

YES=0; RUN_BACKUP=0; SKIP_SITE=0
for a in "$@"; do case $a in
  --yes) YES=1;; --run-backup) RUN_BACKUP=1;; --skip-site) SKIP_SITE=1;;
  -h|--help) sed -n '2,12p' "$0"; exit 0;;
  *) echo "unknown option: $a" >&2; exit 2;; esac; done

RESULTS=(); FAILS=0
log()  { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
step() { log ""; log "=== $* ==="; }
pass() { RESULTS+=("PASS | $1"); log "  [PASS] $1"; }
fail() { RESULTS+=("FAIL | $1"); FAILS=$((FAILS+1)); log "  [FAIL] $1"; }
die()  { fail "$1"; exit 1; }

summary() {
  local rc=$?
  trap - EXIT
  log ""; log "==================== SUMMARY ===================="
  for r in "${RESULTS[@]:-}"; do [[ -n $r ]] && log "$r"; done
  if [[ $rc -ne 0 && $FAILS -eq 0 ]]; then log "FAIL | script aborted unexpectedly (exit $rc) - see log above"; fi
  if [[ $rc -eq 0 && $FAILS -eq 0 ]]; then log "RESULT: ALL CHECKS PASSED"; else log "RESULT: FAILED"; [[ $rc -eq 0 ]] && rc=1; fi
  log "Evidence directory: $LOG_DIR"
  exit "$rc"
}

[[ $YES -eq 1 ]] || { echo "Refusing to run: this destroys $WEB_TARGET. Re-run with --yes." >&2; exit 2; }
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_DIR/dr-test.log") 2>&1
trap summary EXIT

inv_value() {  # inv_value <host> <key>  -> value from Terraform-generated inventory.yml
  python3 - "$INVENTORY" "$1" "$2" <<'PY'
import sys, yaml
inv = yaml.safe_load(open(sys.argv[1])); host, key = sys.argv[2], sys.argv[3]
def hosts(node):
    for g in (node.get("children") or {}).values():
        yield from (g.get("hosts") or {}).items()
        yield from hosts(g)
allvars = inv["all"].get("vars", {})
for name, hv in hosts(inv["all"]):
    if name == host:
        print((hv or {}).get(key, allvars.get(key, ""))); break
else:
    sys.exit(f"host {host} not in inventory")
PY
}
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$1/" || true; }

# ------------------------------------------------------------------ 0 preflight
step "0. Preflight"
for c in terraform ansible-playbook ssh curl python3 sha256sum; do
  command -v "$c" >/dev/null || die "required command missing: $c"
done
[[ -f $INVENTORY ]] || die "inventory not found: $INVENTORY (run terraform apply first)"
[[ -f $ANSIBLE_DIR/restore.yml ]] || die "restore.yml not found in $ANSIBLE_DIR"
ADMIN_USER="$(inv_value vm-web-prod ansible_user)"
WEB_IP="$(inv_value vm-web-prod ansible_host)"
BACKUP_IP="$(inv_value vm-backup-prod ansible_host)"
[[ -n $WEB_IP && -n $BACKUP_IP ]] || die "could not read IPs from inventory"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
ssh_web()    { ssh "${SSH_OPTS[@]}" "$ADMIN_USER@$WEB_IP" "$@"; }
ssh_backup() { ssh "${SSH_OPTS[@]}" "$ADMIN_USER@$BACKUP_IP" "$@"; }
log "web=$WEB_IP backup=$BACKUP_IP user=$ADMIN_USER evidence=$LOG_DIR"
pass "preflight (tools, inventory, restore.yml present)"

# ------------------------------------------------------------------ 1 baseline
step "1. Baseline before teardown"
[[ "$(http_code "$WEB_IP")" == 200 ]] && pass "baseline: Web VM serves HTTP 200" || die "baseline: Web VM is not serving HTTP 200"
PRE_ID="$(ssh_web 'cat /etc/machine-id')"
PRE_BACKUP_BOOT="$(ssh_backup 'cat /proc/sys/kernel/random/boot_id')"
log "web machine-id=$PRE_ID  backup boot_id=$PRE_BACKUP_BOOT"

if [[ $RUN_BACKUP -eq 1 ]]; then
  if [[ -n $BACKUP_CMD ]]; then
    ssh_web "$BACKUP_CMD" && pass "ran BACKUP_CMD on Web VM" || die "backup job failed"
  elif [[ -f $ANSIBLE_DIR/seed_backup.yml ]]; then
    (cd "$ANSIBLE_DIR" && ansible-playbook -i "$INVENTORY" seed_backup.yml) > "$LOG_DIR/seed-backup.log" 2>&1 \
      && pass "took a fresh backup via seed_backup.yml (stand-in until M4 lands)" || die "seed_backup.yml failed (see seed-backup.log)"
  else
    die "--run-backup needs BACKUP_CMD (the M4 backup command to run on the Web VM)"
  fi
fi

MANIFEST_EPOCH="$(ssh_web 'date +%s')"
ssh_web 'sudo find /var/www/html /etc/nginx -type f | LC_ALL=C sort | xargs -r sudo sha256sum' > "$LOG_DIR/manifest.sha256"
[[ -s $LOG_DIR/manifest.sha256 ]] || die "original manifest is empty"
log "original manifest: $(wc -l < "$LOG_DIR/manifest.sha256") files -> $LOG_DIR/manifest.sha256"
pass "original content manifest captured"

LATEST_PATH="$(ssh_backup "ls -1t $BACKUP_DIR_REMOTE/backup_*.tar.gz | head -n 1")"
[[ -n $LATEST_PATH ]] || die "no backup archive on Backup VM"
LATEST_NAME="$(basename "$LATEST_PATH")"
PRE_ARCHIVE_SUM="$(ssh_backup "sudo sha256sum $LATEST_PATH" | awk '{print $1}')"
ARCHIVE_EPOCH="$(ssh_backup "stat -c %Y $LATEST_PATH")"
log "restore will use pinned archive $LATEST_NAME ($PRE_ARCHIVE_SUM)"
if (( ARCHIVE_EPOCH < MANIFEST_EPOCH )); then
  log "  WARN: newest backup is older than the manifest. If site content changed since, the final"
  log "        checksum validation will FAIL (correctly). Use --run-backup for a current backup."
fi
pass "backup archive located: $LATEST_NAME"

# ------------------------------------------------------------------ 2 teardown
step "2. Teardown Web VM (targeted destroy)"
PLAN="$LOG_DIR/destroy.tfplan"
terraform -chdir="$TF_DIR" plan -destroy -target="$WEB_TARGET" -input=false -out="$PLAN"
terraform -chdir="$TF_DIR" show -json "$PLAN" > "$LOG_DIR/destroy-plan.json"
python3 - "$LOG_DIR/destroy-plan.json" <<'PY' || die "destroy-plan guard: plan would delete something other than the Web VM - NOT applying"
import json, sys
allowed  = {"azurerm_linux_virtual_machine.web_vm", "null_resource.generate_ansible_inventory"}
plan = json.load(open(sys.argv[1]))
deletes = {rc["address"] for rc in plan.get("resource_changes", []) if "delete" in rc["change"]["actions"]}
print("plan deletes:", ", ".join(sorted(deletes)) or "(nothing)")
extra = sorted(deletes - allowed)
if extra: sys.exit("unexpected deletions: " + ", ".join(extra))
if "azurerm_linux_virtual_machine.web_vm" not in deletes: sys.exit("web VM is not in the destroy plan")
PY
pass "destroy plan only touches Web VM (backup VM, NICs, IPs, NSGs untouched)"
terraform -chdir="$TF_DIR" apply -input=false "$PLAN"
if command -v az >/dev/null; then az vm list -g "$RG_NAME" -d -o table | tee "$LOG_DIR/az-vm-list-after-destroy.txt" || true; fi
[[ "$(http_code "$WEB_IP")" != 200 ]] && pass "Web VM is down after teardown" || die "Web VM still answering after destroy"
ssh_backup 'true' && pass "Backup VM still reachable after teardown" || die "Backup VM unreachable after teardown"

# ------------------------------------------------------------------ 3 rebuild
step "3. Rebuild Web VM (terraform apply)"
T0=$(date +%s)
terraform -chdir="$TF_DIR" apply -input=false -auto-approve
log "rebuild took $(( $(date +%s) - T0 ))s"
NEW_WEB_IP="$(inv_value vm-web-prod ansible_host)"
[[ "$NEW_WEB_IP" == "$WEB_IP" ]] && pass "Web VM kept its static public IP ($WEB_IP)" \
  || { log "  WARN: IP changed $WEB_IP -> $NEW_WEB_IP (inventory regenerated)"; WEB_IP="$NEW_WEB_IP"; pass "inventory regenerated with new Web IP"; }

# ------------------------------------------------------------------ 4 converge + restore
step "4. Re-converge and restore"
for i in $(seq 1 60); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$ADMIN_USER@$WEB_IP" true 2>/dev/null && break
  [[ $i -lt 60 ]] || die "rebuilt Web VM never accepted SSH"
  sleep 10
done
bash "$ANSIBLE_DIR/files/refresh_known_hosts.sh" "$WEB_IP" "$HOME/.ssh/known_hosts"
pass "rebuilt VM reachable over SSH; host key refreshed"

cd "$ANSIBLE_DIR"
if [[ $SKIP_SITE -eq 0 && -f site.yml ]]; then
  ansible-playbook -i "$INVENTORY" site.yml 2>&1 | tee "$LOG_DIR/site.log"
  pass "site.yml converged the rebuilt Web VM"
else
  log "site.yml skipped (not present or --skip-site); restore.yml installs nginx itself"
fi

ANSIBLE_NOCOLOR=1 ansible-playbook -i "$INVENTORY" restore.yml \
  -e "restore_backup_file=$LATEST_NAME" -e "restore_content_manifest=$LOG_DIR/manifest.sha256" \
  2>&1 | tee "$LOG_DIR/restore.log"
pass "restore.yml completed (includes archive + manifest verification)"
cd "$ROOT"

# ------------------------------------------------------------------ 5 validate
step "5. Validation"
curl -sI --max-time 10 "http://$WEB_IP/" | tee "$LOG_DIR/curl-head.txt" || true
[[ "$(http_code "$WEB_IP")" == 200 ]] && pass "curl -I http://$WEB_IP -> 200 OK" || fail "Web VM not serving HTTP 200 after restore"

if ssh_web 'sudo sha256sum -c -' < "$LOG_DIR/manifest.sha256" > "$LOG_DIR/sha256-check.txt" 2>&1; then
  pass "sha256sum -c: all $(grep -c ': OK$' "$LOG_DIR/sha256-check.txt") files match the original manifest"
else
  fail "sha256sum -c reported mismatches (see $LOG_DIR/sha256-check.txt)"; grep -v ': OK$' "$LOG_DIR/sha256-check.txt" | head || true
fi

POST_ID="$(ssh_web 'cat /etc/machine-id')"
[[ "$POST_ID" != "$PRE_ID" ]] && pass "Web VM really was rebuilt (machine-id changed)" || fail "machine-id unchanged - VM was not rebuilt"

POST_BOOT="$(ssh_backup 'cat /proc/sys/kernel/random/boot_id')"
POST_SUM="$(ssh_backup "sudo sha256sum $LATEST_PATH" | awk '{print $1}')"
[[ "$POST_BOOT" == "$PRE_BACKUP_BOOT" && "$POST_SUM" == "$PRE_ARCHIVE_SUM" ]] \
  && pass "Backup VM untouched (same boot, restored archive checksum unchanged)" \
  || fail "Backup VM changed during the drill"

if terraform -chdir="$TF_DIR" plan -detailed-exitcode -input=false > "$LOG_DIR/final-plan.txt" 2>&1; then
  pass "terraform plan after rebuild: No changes"
else
  fail "terraform plan shows drift after rebuild (see final-plan.txt)"
fi

# ------------------------------------------------------------------ 6 idempotency
step "6. Idempotency - run restore.yml again"
cd "$ANSIBLE_DIR"
ANSIBLE_NOCOLOR=1 ansible-playbook -i "$INVENTORY" restore.yml \
  -e "restore_backup_file=$LATEST_NAME" -e "restore_content_manifest=$LOG_DIR/manifest.sha256" \
  2>&1 | tee "$LOG_DIR/restore-rerun.log" || true
cd "$ROOT"
if grep -Eq 'vm-web-prod +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0' "$LOG_DIR/restore-rerun.log" \
   && ! grep -Eq 'failed=[1-9]|unreachable=[1-9]' "$LOG_DIR/restore-rerun.log"; then
  pass "restore.yml re-run: changed=0 failed=0"
else
  fail "restore.yml re-run was not idempotent (see restore-rerun.log)"
fi
