#!/bin/bash
rooty="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

directory="$rooty/../ansible/inventory.yml"

get_ip() {
    local host="$1"
    awk -v target="$host:" '
        $1 == target { found=1; next }
        found && /ansible_host:/ { print $2; exit }
    ' "$directory"
}

web-ip=$(get_ip "vm-web-prod")
#source_IP=$(get_ip "vm-backup-prod")

web_server=azureuser@$web-ip
source=/var/www/html/
ssh-key=$HOME/.ssh/id_ed25519
destination=$HOME/backups/$(date +%F_%H%M)

echo "0 2 * * * $(realpath "$0") >> $HOME/backup.log 2>&1" | crontab -

mkdir -p "$destination"
rsync -a -e "ssh -i $ssh-key" "$web_server:$source" "$destination/" || exit 1

cd "$destination" && find . -type f ! -name SHA256SUMS -exec sha256sum {} + > SHA256SUMS

find "$HOME/backups" -mindepth 1 -maxdepth 1 -mtime +7 -exec rm -rf {} +