#!/usr/bin/env bash
# CI only, on a disposable Docker runner. No mail services or S3 account required.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source lib/engine.sh
source lib/sources.sh
source lib/restore.sh
die() { echo "$*" >&2; exit 1; }
mode=docker
tmp=$(mktemp -d)
state=$tmp/state
runtime=$state
stack=omktest$(openssl rand -hex 8)
fixture=$state/source
project=$fixture/project
archives=$fixture/exports/mailcow-test
mkdir -p "$project" "$archives" "$fixture/mail/cur" "$state/repo"
echo message > "$fixture/mail/cur/mail"
echo "COMPOSE_PROJECT_NAME=$stack" > "$project/mailcow.conf"
ln -s mailcow.conf "$project/.env"
cp "$project/mailcow.conf" "$archives"
touch "$archives/.$(uname -m)"
cat >"$project/docker-compose.yml" <<'YML'
services:
  dovecot-mailcow:
    image: busybox
    volumes: ['vmail-vol-1:/var/vmail', 'crypt-vol-1:/mail_crypt']
  redis-mailcow:
    image: busybox
    volumes: ['redis-vol-1:/data']
  mysql-mailcow:
    image: busybox
    volumes: ['mysql-vol-1:/var/lib/mysql']
  postfix-mailcow:
    image: busybox
    volumes: ['postfix-vol-1:/var/spool/postfix']
  rspamd-mailcow:
    image: busybox
    volumes: ['rspamd-vol-1:/var/lib/rspamd']
volumes:
  vmail-vol-1: {}
  crypt-vol-1: {}
  redis-vol-1: {}
  mysql-vol-1: {}
  postfix-vol-1: {}
  rspamd-vol-1: {}
YML
mkdir -p "$state"/{crypt,redis,rspamd,postfix,backup_mariadb}
for file in crypt/ecprivkey.pem crypt/ecpubkey.pem redis/dump.rdb backup_mariadb/xtrabackup_checkpoints; do
    echo example > "$state/$file"
done
for component in crypt redis rspamd postfix mariadb; do
    root=$component
    [[ $root != mariadb ]] || root=backup_mariadb
    tar -P --zstd -C "$state" --transform='s|^|/|' -cf "$archives/backup_$component.tar.zst" "$root"
done

cp config/rustic.toml "$state/config.toml"
cat >>"$state/config.toml" <<'TOML'
host = "demo"
[forget]
filter-hosts = ["demo"]
filter-labels = ["octomailkeep"]
group-by = "host,label,paths"
keep-within = "7d"
TOML
openssl rand -hex 32 > "$state/password"
rustic() {
    docker run --rm --read-only --network none --env TZ=UTC0 \
        --mount "type=bind,src=$state/repo,dst=/repo" \
        --mount "type=bind,src=$state/password,dst=/test/password,readonly" \
        --mount "type=bind,src=$state/config.toml,dst=/test/config.toml,readonly" \
        "${mounts[@]}" "$image" --log-level error -P /test/config.toml -r /repo -p /test/password "$@"
}
rustic --version | grep -F '0.12.1'
rustic init
for part in project exports mail; do
    mounts+=(--mount "type=bind,src=$fixture/$part,dst=/source/$part,readonly")
done
for day in 01 04 10; do
    rustic backup --time "2024-01-$day 12:00:00+0000" /source
done
mounts=()
rustic ls --json latest:/source | jq -e 'sort == ["exports","mail","project"]'
rustic forget
rustic snapshots --json | jq -e '[.[].snapshots[].time[:10]] | sort == ["2024-01-04","2024-01-10"]'
rustic check --read-data

redeploy_snapshot latest "$tmp/new"
cmp "$project/mailcow.conf" "$tmp/new/project/mailcow.conf"
for file in vmail/cur/mail mysql/xtrabackup_checkpoints crypt/ecprivkey.pem redis/dump.rdb; do
    docker run --rm --network none --read-only \
        --mount "type=volume,src=${stack}_${file%%/*}-vol-1,dst=/data,readonly,volume-nocopy" \
        ghcr.io/mailcow/backup:latest /bin/test -s "/data/${file#*/}"
done
echo 'Docker redeployment and seven-day retention passed.'
