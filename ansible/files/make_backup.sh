#!/usr/bin/env bash
# make_backup.sh [outdir=/var/tmp] [root=/]
# STAND-IN for the M4 backup job (see ansible/seed_backup.yml). Creates a root-relative tarball of the
# site content and NGINX config - the layout restore.yml expects - and prints: CREATED <name> <sha256>
set -euo pipefail
outdir=${1:-/var/tmp}; root=${2:-/}
name="backup_$(date +%F_%H%M%S).tar.gz"
tar -czpf "$outdir/$name" -C "$root" var/www/html etc/nginx
chmod 0600 "$outdir/$name"
echo "CREATED $name $(sha256sum "$outdir/$name" | cut -d' ' -f1)"
