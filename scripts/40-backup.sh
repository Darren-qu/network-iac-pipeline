#!/usr/bin/env bash
# Step 5. Nightly backups of Gitea and NetBox, pulled by a separate backup VM.
#   1. backup VM:   sudo bash scripts/40-backup.sh collector     (creates the pull keys, prints them)
#   2. Gitea VM:    sudo bash scripts/40-backup.sh source-gitea  (paste the pull_gitea key)
#   3. NetBox VM:   sudo bash scripts/40-backup.sh source-netbox (paste the pull_netbox key)
#   4. backup VM:   sudo bash scripts/40-backup.sh collector     (again: trusts the two hosts, pulls once)
# Pull model: each source only lets its key READ its own backup folder (rrsync -ro). A compromised source can
# neither reach nor delete what the backup VM keeps. Sources keep the newest set; the backup VM keeps 14 days.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root; need_ubuntu
ROLE=${1:-}

# source_setup NAME DIR: read-only pull account "iacbackup" for the folder DIR
source_setup() {
  install_packages rsync openssh-server
  id iacbackup >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/iacbackup --shell /bin/sh iacbackup
  passwd -l iacbackup >/dev/null
  install -d -m 0750 -o root -g iacbackup "$2"
  install -d -m 0700 -o iacbackup -g iacbackup /home/iacbackup/.ssh
  # One line per backup folder, so Gitea and NetBox can share a VM (each key still reads only its own folder).
  touch /home/iacbackup/.ssh/authorized_keys
  if ! grep -qF "rrsync -ro $2\"" /home/iacbackup/.ssh/authorized_keys; then
    read -rp "   paste the pull_$1 public key the collector printed (ssh-ed25519 ...): " key
    [[ $key =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || die "that is not an ed25519 public key"
    echo "command=\"/usr/bin/rrsync -ro $2\",restrict $key" >> /home/iacbackup/.ssh/authorized_keys
  fi
  chown iacbackup:iacbackup /home/iacbackup/.ssh/authorized_keys; chmod 0600 /home/iacbackup/.ssh/authorized_keys
  ok "iacbackup may read $2 only"
}

case $ROLE in
source-gitea)
  [ -f /opt/gitea/docker-compose.yml ] || die "run on the Gitea VM after scripts/10-gitea.sh"
  source_setup gitea /var/backups/gitea
  cat > /usr/local/sbin/gitea-backup.sh <<'JOB'
#!/usr/bin/env bash
# Nightly Gitea backup (root cron, from scripts/40-backup.sh). Keeps only the newest set here.
set -euo pipefail
out=/var/backups/gitea
ts=$(date -u +%Y%m%dT%H%M%SZ)
tmp=$(mktemp -d "$out/.run-XXXXXX"); trap 'rm -rf "$tmp"' EXIT
dc() { docker compose -f /opt/gitea/docker-compose.yml "$@"; }
# Dump inside the container's own /tmp (the git user cannot write /data), then copy it out.
# The repositories folder exists only after the first repository; gitea dump fails without it.
docker exec -u git gitea mkdir -p /data/git/repositories
docker exec -u git -w /tmp gitea gitea dump -c /data/gitea/conf/app.ini --type tar.gz --tempdir /tmp -f "/tmp/gitea-dump-$ts.tar.gz" >"$tmp/dump.log" 2>&1 \
  || { cat "$tmp/dump.log" >&2; exit 1; }
rm -f "$tmp/dump.log"
docker cp "gitea:/tmp/gitea-dump-$ts.tar.gz" "$tmp/"
docker exec gitea rm -f "/tmp/gitea-dump-$ts.tar.gz"
dc exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom' > "$tmp/gitea-db-$ts.dump"
# Both must be readable: an unreadable dump is not a backup. (Captured first: grep -q in a pipe + pipefail can fail.)
tar tzf "$tmp/gitea-dump-$ts.tar.gz" >/dev/null
toc=$(dc exec -T db pg_restore --list < "$tmp/gitea-db-$ts.dump")
grep -q 'TABLE DATA public repository' <<< "$toc"
repos=$(dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select count(*) from repository"')
(cd "$tmp" && sha256sum gitea-* > SHA256SUMS)
printf 'gitea %s repositories=%s\n' "$ts" "$repos" > "$tmp/MANIFEST"
find "$out" -maxdepth 1 -type f -delete
mv "$tmp"/* "$out"/
chgrp iacbackup "$out"/* && chmod 0640 "$out"/*
echo "gitea backup $ts ok (repositories=$repos)"
JOB
  chmod 0750 /usr/local/sbin/gitea-backup.sh
  echo '20 2 * * * root /usr/local/sbin/gitea-backup.sh >> /var/log/gitea-backup.log 2>&1' > /etc/cron.d/gitea-backup
  say "First run"
  /usr/local/sbin/gitea-backup.sh
  ls -l /var/backups/gitea | sed 's/^/   /'
  ;;

source-netbox)
  [ -f /opt/netbox-docker/docker-compose.yml ] || die "run on the NetBox VM after scripts/20-netbox.sh"
  source_setup netbox /var/backups/netbox
  cat > /usr/local/sbin/netbox-backup.sh <<'JOB'
#!/usr/bin/env bash
# Nightly NetBox backup (root cron, from scripts/40-backup.sh). Database (pg_dump custom format) and media.
set -euo pipefail
out=/var/backups/netbox
ts=$(date -u +%Y%m%dT%H%M%SZ)
tmp=$(mktemp -d "$out/.run-XXXXXX"); trap 'rm -rf "$tmp"' EXIT
cd /opt/netbox-docker
docker compose exec -T postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom' > "$tmp/netbox-$ts.dump"
docker compose exec -T netbox tar czf - -C /opt/netbox/netbox/media . > "$tmp/netbox-media-$ts.tgz"
toc=$(docker compose exec -T postgres pg_restore --list < "$tmp/netbox-$ts.dump")
grep -q 'TABLE DATA public dcim_device' <<< "$toc" || { echo "netbox dump has no dcim_device data - not a usable backup" >&2; exit 1; }
devices=$(docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select count(*) from dcim_device"')
(cd "$tmp" && sha256sum netbox-* > SHA256SUMS)
printf 'netbox %s devices=%s\n' "$ts" "$devices" > "$tmp/MANIFEST"
find "$out" -maxdepth 1 -type f -delete
mv "$tmp"/* "$out"/
chgrp iacbackup "$out"/* && chmod 0640 "$out"/*
echo "netbox backup $ts ok (devices=$devices)"
JOB
  chmod 0750 /usr/local/sbin/netbox-backup.sh
  echo '15 2 * * * root /usr/local/sbin/netbox-backup.sh >> /var/log/netbox-backup.log 2>&1' > /etc/cron.d/netbox-backup
  say "First run"
  /usr/local/sbin/netbox-backup.sh
  ls -l /var/backups/netbox | sed 's/^/   /'
  ;;

collector)
  install_packages rsync openssh-client curl
  U=iacpull; H=/var/lib/iacpull
  id $U >/dev/null 2>&1 || useradd --system --create-home --home-dir $H --shell /bin/bash $U
  install -d -m 0700 -o $U -g $U $H/.ssh /srv/backups
  say "Pull keys (one per source)"
  for s in gitea netbox; do
    [ -f "$H/.ssh/pull_$s" ] || sudo -u $U ssh-keygen -q -t ed25519 -N '' -C "$(hostname -s)-pull-$s" -f "$H/.ssh/pull_$s"
    echo "   pull_$s: $(cat "$H/.ssh/pull_$s.pub")"
  done

  say "Source host keys"
  for h in "$GITEA_HOST" "$NETBOX_HOST"; do
    if ssh-keygen -F "$h" -f "$H/.ssh/known_hosts" >/dev/null 2>&1; then ok "$h trusted already"; continue; fi
    scan=$(ssh-keyscan -t ed25519 "$h" 2>/dev/null) || { echo "   $h: no SSH answer yet - run this again after the source step"; continue; }
    ssh-keygen -lf - <<< "$scan" | sed 's/^/   /'
    echo "   Compare on $h:  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
    if confirm "   Same fingerprint for $h?"; then printf '%s\n' "$scan" >> "$H/.ssh/known_hosts"; chown $U:$U "$H/.ssh/known_hosts"; else die "$h not trusted"; fi
  done

  cat > /usr/local/bin/pull-backups <<JOB
#!/usr/bin/env bash
# Nightly on the backup VM (cron, user $U, from scripts/40-backup.sh): pull the newest set of each source,
# check it, keep 14 days, mail if anything failed.
set -uo pipefail
dest=/srv/backups
day=\$(date -u +%F)
keep_days=14
smtp=smtp://$SMTP_HOST:$SMTP_PORT from=$ALERT_FROM to=$ALERT_TO
report=\$(mktemp); fail=
JOB
  cat >> /usr/local/bin/pull-backups <<'JOB'
pull() {  # $1 = name, $2 = user@host
  local name=$1 src=$2 dir=$dest/$1/$day stamp age_h
  mkdir -p "$dir"
  if ! rsync -a --delete --timeout=300 -e "ssh -i $HOME/.ssh/pull_$name -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=20" "$src:" "$dir/" 2>>"$report"; then
    fail+=" $name"; echo "$name: pull from $src FAILED" >> "$report"; return
  fi
  if ! (cd "$dir" && sha256sum --quiet -c SHA256SUMS) >>"$report" 2>&1; then
    fail+=" $name"; echo "$name: checksum FAILED" >> "$report"; return
  fi
  # The set must be from the last 26 hours, else the source's own job has stopped.
  stamp=$(awk '{print $2}' "$dir/MANIFEST" 2>/dev/null)
  age_h=$(( ($(date -u +%s) - $(date -u -d "$(sed -E 's/(....)(..)(..)T(..)(..)(..)Z/\1-\2-\3 \4:\5:\6/' <<< "$stamp")" +%s 2>/dev/null || echo 0)) / 3600 ))
  if [ -z "$stamp" ] || [ "$age_h" -gt 26 ]; then
    fail+=" $name"; echo "$name: newest backup is ${age_h}h old (MANIFEST: ${stamp:-none}) - the source job did not run" >> "$report"; return
  fi
  echo "$name: ok $(cat "$dir/MANIFEST") $(du -sh "$dir" | cut -f1)" >> "$report"
}
JOB
  cat >> /usr/local/bin/pull-backups <<JOB
pull gitea iacbackup@$GITEA_HOST
pull netbox iacbackup@$NETBOX_HOST
JOB
  cat >> /usr/local/bin/pull-backups <<'JOB'
find "$dest" -mindepth 2 -maxdepth 2 -type d -name '20??-??-??' -mtime +"$keep_days" -exec rm -rf {} +
{ date -u +"%FT%TZ"; cat "$report"; } > "$dest/STATUS"
if [ -n "$fail" ]; then
  { printf 'From: %s\nTo: %s\nSubject: [iac] backup RED:%s\n\n' "$from" "$to" "$fail"; cat "$report"; } |
    curl -sS --max-time 20 --url "$smtp" --mail-from "$from" --mail-rcpt "$to" -T - || true
  cat "$report"; rm -f "$report"; exit 1
fi
cat "$report"; rm -f "$report"
JOB
  chmod 0755 /usr/local/bin/pull-backups
  echo "0 3 * * * $U /usr/local/bin/pull-backups >> $H/pull-backups.log 2>&1" > /etc/cron.d/pull-backups
  ok "nightly 03:00 pull, 14 days kept in /srv/backups"

  if [ -s "$H/.ssh/known_hosts" ] && confirm "   Pull once now (only after both source steps ran)?"; then
    sudo -u $U -H /usr/local/bin/pull-backups && ok "first pull green" || echo "   RED - see the lines above"
  fi
  ;;

*) die "usage: $0 collector|source-gitea|source-netbox" ;;
esac
say "Done"
