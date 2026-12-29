#!/usr/bin/env bash
# Exercise both paths as an ordinary user. Archive handling uses real tar and zstd.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=/dev/null
source lib/sources.sh
die() { echo "$*" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
state=$tmp/state
project=$tmp/project
mail_dir=$tmp/mail
keys_dir=$tmp/keys
mkdir -p "$state" "$project" "$mail_dir"/{cur,new,tmp} "$keys_dir"
fresh() { work=$(mktemp -d "$state/run.XXXXXXXX"); }
reject() {
    if ( "$@" ) >"$tmp/out" 2>"$tmp/err"; then
        die "Unexpected success for $1 (${fault:-no fault})"
    fi
    [[ -s $tmp/err ]] || die "Missing failure message for $1"
}

docker() {
    if [[ $mode == native ]]; then touch "$tmp/unexpected-docker"; return 1; fi
    case "$*" in
        'compose ps -q '*)
            [[ $PWD == "$project" ]] || return 1
            [[ $fault == "$4" ]] || echo "$4-id"
            ;;
        'ps --no-trunc -qf name=redis-mailcow')
            echo redis-mailcow-id-full
            if [[ $fault == ambiguous ]]; then echo second-id; fi
            ;;
        'inspect -f {{.Id}} redis-mailcow-id') echo redis-mailcow-id-full ;;
        'inspect -f '*Labels*) echo demo ;;
        'inspect -f '*Mounts*)
            if [[ $fault == bind ]]; then echo custom; else echo demo_vmail-vol-1; fi
            ;;
        'volume inspect demo_vmail-vol-1') [[ $fault != missing-volume ]] ;;
        *) return 1 ;;
    esac
}

# None of the native operations may contact Docker.
export mode=native fault=''
exporter=''
echo sample >"$project/config"
reject check_sources
echo sample >"$keys_dir/key"
check_sources
fresh
prepare_sources
[[ -s $work/exports/manifest.txt && $(stat -c %a "$work/exports") == 700 ]]
reject prepare_sources
mail_dir=$tmp/missing reject check_sources
project=$tmp/missing reject check_sources
exporter=$tmp/export
reject check_sources
cat >"$exporter" <<'EXPORT'
#!/usr/bin/env bash
set -eu
[[ $1 == /* && -d $1 && -z $(ls -A "$1") ]]
mkdir "$1/db"
case "$fault" in
    empty) touch "$1/db/dump" ;;
    link) ln -s "$0" "$1/db/dump" ;;
    error) echo partial >"$1/db/dump"; exit 2 ;;
    *) echo complete >"$1/db/dump" ;;
esac
EXPORT
reject check_sources
chmod +x "$exporter"
check_sources
fresh
prepare_sources
grep -Fxq complete "$work/exports/db/dump"
for fault in empty link error; do fresh; reject prepare_sources; done
[[ ! -e $tmp/unexpected-docker ]]

mode=docker
fault=''
reject check_sources
mkdir "$project/helper-scripts"
echo 'COMPOSE_PROJECT_NAME=demo' >"$project/mailcow.conf"
ln -s mailcow.conf "$project/.env"
echo 'services: {}' >"$project/docker-compose.yml"

helper=$project/helper-scripts/backup_and_restore.sh
cat >"$helper" <<'HELPER'
#!/usr/bin/env bash
set -eu
[[ $* == 'backup crypt redis rspamd postfix mysql' ]]
[[ $(stat -c %a "$MAILCOW_BACKUP_LOCATION") == 755 ]]
out=$MAILCOW_BACKUP_LOCATION/mailcow-export
mkdir "$out"
cp mailcow.conf "$out/"
if [[ $fault != arch ]]; then touch "$out/.$(uname -m)"; fi
if [[ $fault == config ]]; then echo mismatch >>"$out/mailcow.conf"; fi
if [[ $fault != redis-save ]]; then echo OK; fi
cd "$MAILCOW_BACKUP_LOCATION/.."
mkdir crypt redis rspamd postfix backup_mariadb
echo sample | tee crypt/{ecprivkey,ecpubkey}.pem redis/dump.rdb backup_mariadb/xtrabackup_checkpoints >/dev/null
if [[ $fault == key ]]; then : >crypt/ecprivkey.pem; fi
if [[ $fault == dump ]]; then rm redis/dump.rdb; fi
if [[ $fault == database ]]; then rm backup_mariadb/xtrabackup_checkpoints; fi
for dir in crypt redis rspamd postfix backup_mariadb; do
    tar --zstd -Pcf "$out/backup_${dir#backup_}.tar.zst" --transform 's|^|/|' "$dir"
done
if [[ $fault == corrupt ]]; then truncate -s -3 "$out/backup_postfix.tar.zst"; fi
if [[ $fault == missing ]]; then rm "$out/backup_rspamd.tar.zst"; fi
if [[ $fault == duplicate ]]; then mkdir "$MAILCOW_BACKUP_LOCATION/mailcow-second"; fi
if [[ $fault == helper ]]; then exit 1; fi
HELPER
chmod +x "$helper"
for fault in dovecot-mailcow redis-mailcow mysql-mailcow ambiguous bind missing-volume; do
    reject check_sources
done
fault=''
before=$PWD
check_sources
[[ ${volume:?} == demo_vmail-vol-1 && $PWD == "$before" ]]
fresh
prepare_sources
[[ $PWD == "$before" && -s $work/exports/mailcow-export/backup_mariadb.tar.zst ]]
# Validate a separately restored tree without the original project or helper log.
saved=$work
cp -a "$project" "$tmp/recovered"
rm "$state/mailcow.log"
fresh
out=$saved/exports/mailcow-export
validate_exports "$tmp/recovered" "$saved/exports"
touch "$out/backup_mysql.gz"
reject validate_exports "$tmp/recovered" "$saved/exports"
rm "$out/backup_mysql.gz"
archive=$out/backup_postfix.tar.zst
mv "$archive" "$tmp/queue"
ln -s "$tmp/queue" "$archive"
reject validate_exports "$tmp/recovered" "$saved/exports"
rm "$archive"
tar --zstd -Pcf "$archive" -C "$saved" postfix redis
reject validate_exports "$tmp/recovered" "$saved/exports"
tar --zstd -Pcf "$archive" -C "$saved" --transform 's|^|/postfix/../|' postfix
reject validate_exports "$tmp/recovered" "$saved/exports"
for fault in arch config redis-save key dump database corrupt missing duplicate helper; do
    fresh
    reject prepare_sources
done
echo 'Source tests passed'
