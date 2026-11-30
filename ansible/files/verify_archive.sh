#!/usr/bin/env bash
# verify_archive.sh <backup_dir> <archive_name> <manifest_name>
# Runs on the Backup VM. Verifies ONE archive against its SHA-256 manifest entry.
# Pruned archives may be absent from the manifest and unrelated entries may point at
# files that no longer exist, so only the line for the chosen archive is checked.
# On success prints a last line:  VERIFIED <archive_name> <sha256>
set -euo pipefail
dir=${1:?backup dir}; name=${2:?archive name}; manifest=${3:?manifest name}

[[ $name != */* && $manifest != */* ]] || { echo "ERROR: archive/manifest must be bare file names" >&2; exit 2; }
cd "$dir"
[[ -f $name     ]] || { echo "ERROR: archive $dir/$name not found" >&2; exit 2; }
[[ -f $manifest ]] || { echo "ERROR: manifest $dir/$manifest not found" >&2; exit 2; }

line=$(awk -v n="$name" '{f=$2; sub(/^\*/,"",f); sub(/^\.\//,"",f); if (f==n) print}' "$manifest")
[[ -n $line ]] || { echo "ERROR: $name has no entry in $manifest" >&2; exit 3; }

printf '%s\n' "$line" | sha256sum -c - >&2 || { echo "ERROR: checksum mismatch for $name" >&2; exit 4; }
echo "VERIFIED $name $(printf '%s\n' "$line" | awk 'NR==1{print $1}')"
