#!/usr/bin/env python3
"""Static checks for ansible/restore.yml (used because ansible-playbook/ansible-lint may not be installed).
Does NOT replace `ansible-playbook --syntax-check` / `ansible-lint` - run those too (see docs)."""
import re, subprocess, sys, pathlib, yaml
from jinja2 import Environment, meta, TemplateSyntaxError

ROOT = pathlib.Path(__file__).resolve().parents[2]
AN = ROOT / "ansible"
fails = 0
def ok(m):  print("  PASS ", m)
def bad(m):
    global fails; fails += 1; print("  FAIL ", m)

play = yaml.safe_load((AN / "restore.yml").read_text())
defaults = yaml.safe_load((AN / "vars/restore.yml").read_text())

# ---- structure
(ok if isinstance(play, list) and len(play) == 4 else bad)("4 plays parsed")
want_hosts = ["localhost", "backupservers", "webservers", "localhost"]
(ok if [p["hosts"] for p in play] == want_hosts else bad)(f"play order/hosts = {[p['hosts'] for p in play]}")
(ok if all(p.get("name") for p in play) else bad)("every play is named")

def walk(tasks):
    for t in tasks or []:
        yield t
        for k in ("block", "rescue", "always"):
            if k in t: yield from walk(t[k])
all_tasks = [t for p in play for key in ("tasks", "handlers") for t in walk(p.get(key))]
KNOWN = {"assert","wait_for","script","find","set_fact","file","fetch","wait_for_connection","setup","command",
         "apt","copy","stat","meta","service","uri","debug","fail"}
unnamed = [t for t in all_tasks if not t.get("name")]
(ok if not unnamed else bad)(f"all {len(all_tasks)} tasks/handlers are named")
non_fqcn, unknown = [], []
for t in all_tasks:
    mods = [k for k in t if k.startswith("ansible.builtin.")]
    if len(mods) != 1 and "block" not in t: non_fqcn.append(t["name"]); continue
    for m in mods:
        if m.split(".")[-1] not in KNOWN: unknown.append(m)
(ok if not non_fqcn else bad)(f"all tasks use exactly one ansible.builtin.* module {non_fqcn}")
(ok if not unknown else bad)(f"modules are known builtins {unknown}")
(ok if not [t for t in all_tasks if any(k in t for k in ("shell", "ansible.builtin.shell", "raw"))] else bad)("no shell/raw tasks (commands are explicit)")

# ---- module argument names (catches typos like 'chksum')
ALLOWED = {
 "wait_for": {"host","port","search_regex","timeout"}, "script": {"cmd"}, "find": {"paths","patterns","file_type"},
 "file": {"path","state","mode"}, "fetch": {"src","dest","flat"}, "wait_for_connection": {"timeout"},
 "apt": {"name","state","update_cache","cache_valid_time","lock_timeout"},
 "copy": {"src","dest","owner","group","mode"}, "stat": {"path","checksum_algorithm"},
 "service": {"name","state","enabled"}, "uri": {"url","method","status_code","timeout"},
 "assert": {"that","fail_msg"}, "set_fact": None, "debug": {"msg"}, "fail": {"msg"}, "command": {"cmd"}, "setup": set(), "meta": None,
}
arg_errors = []
for t in all_tasks:
    for k, v in t.items():
        if k.startswith("ansible.builtin."):
            allowed = ALLOWED.get(k.split(".")[-1])
            if isinstance(v, dict) and allowed is not None and set(v) - allowed:
                arg_errors.append(f"{t['name']}: {sorted(set(v) - allowed)}")
(ok if not arg_errors else bad)(f"module argument names valid {arg_errors}")

# ---- Jinja: every template compiles; every referenced variable is defined somewhere
class Dummy:
    pass
env = Environment()
for f in ("quote","basename","split","realpath","regex_search","to_json"): env.filters[f] = lambda x, *a, **k: x
for t_ in ("success","failed","changed","skipped","search","match"): env.tests[t_] = lambda x, *a: True
env.filters["sort"] = env.filters["sort"]  # builtin
strings = []
def collect(o):
    if isinstance(o, str): strings.append(o)
    elif isinstance(o, dict): [collect(v) for v in o.values()]
    elif isinstance(o, list): [collect(v) for v in o]
collect(play); collect(defaults)
tpl = [s for s in strings if "{{" in s or "{%" in s]
errs = []
used = set()
for s in tpl:
    try:
        ast = env.parse(s); used |= meta.find_undeclared_variables(ast)
    except TemplateSyntaxError as e: errs.append((s, str(e)))
(ok if not errs else bad)(f"{len(tpl)} Jinja expressions parse {errs}")

# bare-conditions (when/until/failed_when/changed_when/that) are Jinja without braces
conds = []
for t in all_tasks:
    for k in ("when","until","failed_when","changed_when"):
        v = t.get(k)
        if isinstance(v, str): conds.append(v)
        elif isinstance(v, list): conds += [x for x in v if isinstance(x, str)]
    a = t.get("ansible.builtin.assert")
    if a: conds += a["that"] if isinstance(a["that"], list) else [a["that"]]
cerrs = []
for c in conds:
    try: used |= meta.find_undeclared_variables(env.parse("{{ " + c + " }}"))
    except TemplateSyntaxError as e: cerrs.append((c, str(e)))
(ok if not cerrs else bad)(f"{len(conds)} conditionals parse {cerrs}")

registered = {t["register"] for t in all_tasks if "register" in t}
facts = set()
for t in all_tasks:
    sf = t.get("ansible.builtin.set_fact")
    if sf: facts |= set(sf)
play_vars = set()
for p in play: play_vars |= set(p.get("vars", {}))
magic = {"groups","hostvars","inventory_hostname","playbook_dir","item","lookup"}
undefined = sorted(used - set(defaults) - registered - facts - play_vars - magic)
(ok if not undefined else bad)(f"every variable resolves (defaults/register/facts/play vars): undefined={undefined}")

# vars the playbook needs must have defaults
need = ["restore_backup_dir","restore_backup_glob","restore_manifest_name","restore_backup_file","restore_staging_dir",
        "restore_known_hosts","restore_content_manifest","restore_ssh_wait_timeout"]
(ok if all(n in defaults for n in need) else bad)("all restore_* settings have defaults")
(ok if all("vars/restore.yml" in p.get("vars_files", []) for p in play[:3]) else bad)("plays 1-3 load vars/restore.yml")
# handler notified exists
notified = {t["notify"] for t in all_tasks if "notify" in t}
handlers = {h["name"] for p in play for h in p.get("handlers", [])}
(ok if notified <= handlers else bad)(f"notified handlers exist: {notified}")

# ---- behaviours that matter
def task(name_part):
    return next(t for t in all_tasks if name_part in t["name"])
(ok if task("Restore with rollback")["when"] == "drift.rc == 1" else bad)("restore only runs when drift detected (idempotent)")
rb = task("Restore with rollback")
(ok if "rescue" in rb and any("Roll back" in x["name"] for x in rb["rescue"]) else bad)("rescue path rolls back nginx config")
nginx_t = next(x for x in rb["block"] if "Validate the restored NGINX" in x["name"])
(ok if nginx_t["ansible.builtin.command"] == "nginx -t" else bad)("nginx -t validates before restart")
order = [t["name"] for t in play[2]["tasks"][0]["block"]]
idx = lambda s: next(i for i, n in enumerate(order) if s in n)
(ok if idx("Assert archive arrived") < idx("Refuse archives") < idx("Check whether") < idx("Restore with rollback")
         < idx("Apply pending") < idx("Ensure nginx is enabled") < idx("Local health") < idx("Verify restored files") else bad)(
    "web play order: checksum -> layout -> drift -> restore -> restart -> run -> health -> manifest")
(ok if "always" in play[2]["tasks"][0] else bad)("cleanup of staged backup data runs even on failure")
# mutating tasks that are only staging must not count as 'changed'
for n in ("Stage the archive", "Stage the original", "Fetch archive"):
    (ok if task(n).get("changed_when") is False else bad)(f"'{n}...' is staging only -> changed_when: false")
(ok if task("Verify the archive against")["ansible.builtin.script"]["cmd"].startswith("files/verify_archive.sh") else bad)("backup VM verifies archive before fetch")
(ok if task("Replace the stale known_hosts")["changed_when"].startswith("'CHANGED'") else bad)("host-key refresh reports changed only when key changed")

# ---- referenced helper scripts exist & are executable & parse
for s in ("verify_archive.sh","restore_extract.sh","refresh_known_hosts.sh"):
    f = AN / "files" / s
    r = subprocess.run(["bash","-n",str(f)], capture_output=True, text=True)
    (ok if f.exists() and f.stat().st_mode & 0o111 and r.returncode == 0 else bad)(f"files/{s} exists, executable, bash -n clean")
r = subprocess.run(["bash","-n",str(ROOT/"scripts/dr-test.sh")], capture_output=True, text=True)
(ok if r.returncode == 0 else bad)("scripts/dr-test.sh bash -n clean")
# ---- compatibility with the other milestones' real files
site = yaml.safe_load((AN / "site.yml").read_text())
tf = (ROOT / "terraform/compute.tf").read_text()
groups_tf = set(re.findall(r"^\s{10}(webservers|backupservers):", tf, re.M))
site_hosts = {p["hosts"] for p in site}
(ok if site_hosts <= groups_tf and {"webservers","backupservers"} <= groups_tf else bad)(f"site.yml hosts {site_hosts} exist in Terraform inventory {groups_tf}")
bk = yaml.safe_load((AN / "roles/backupserver/tasks/main.yml").read_text())
paths = [t["ansible.builtin.file"]["path"] for t in bk if "ansible.builtin.file" in t]
(ok if defaults["restore_backup_dir"] in paths else bad)(f"restore_backup_dir {defaults['restore_backup_dir']} is the dir the backupserver role creates {paths}")
ws = yaml.safe_load((AN / "roles/webserver/tasks/main.yml").read_text())
(ok if any(t.get("ansible.builtin.apt", {}).get("name") == "nginx" for t in ws) else bad)("webserver role installs nginx (restore.yml also guarantees it)")
(ok if any("/var/www/html" in str(t.get("ansible.builtin.template", {}).get("dest")) for t in ws) else bad)("webserver role deploys into /var/www/html (the restored path)")
seed = yaml.safe_load((AN / "seed_backup.yml").read_text())
(ok if [p["hosts"] for p in seed] == ["webservers","backupservers"] else bad)("seed_backup.yml targets webservers then backupservers")
for pl in seed:
    for t in walk(pl["tasks"]):
        if not t.get("name") or sum(k.startswith("ansible.builtin.") for k in t) != 1: bad(f"seed task problem: {t}")
(ok if (AN/"files/make_backup.sh").stat().st_mode & 0o111 else bad)("files/make_backup.sh executable")
print(f"\nfailures={fails}"); sys.exit(1 if fails else 0)
