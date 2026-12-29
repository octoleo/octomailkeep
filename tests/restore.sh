#!/usr/bin/env bash
# No daemon or existing credentials required. Use real zstd archives and a fake Compose model.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=/dev/null
source lib/sources.sh
# shellcheck source=/dev/null
source lib/restore.sh
die() { echo "$*" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
runtime=$tmp/runtime state=$tmp/state project=$tmp/live
fixture=$tmp/source
archives=$fixture/exports/mailcow-test
mkdir -p "$runtime" "$state" "$project" "$fixture/project" "$archives" "$tmp/volumes"
printf 'COMPOSE_PROJECT_NAME=demo\n' > "$fixture/project/mailcow.conf"
ln -s mailcow.conf "$fixture/project/.env"
cp "$fixture/project/mailcow.conf" "$archives"
touch "$archives/.$(uname -m)"
echo 'services: {}' > "$fixture/project/docker-compose.yml"
mkdir -p "$tmp/data"/{crypt,redis,rspamd,postfix,backup_mariadb}
for file in crypt/ecprivkey.pem crypt/ecpubkey.pem redis/dump.rdb backup_mariadb/xtrabackup_checkpoints; do
    echo example > "$tmp/data/$file"
done
for component in crypt redis rspamd postfix mariadb; do
    root=$component
    [[ $root != mariadb ]] || root=backup_mariadb
    tar --zstd -C "$tmp/data" -cf "$archives/backup_$component.tar.zst" "$root"
done

# Map the actual CLI arguments to an offline filesystem for assertions.
full_id=$(printf '%064d' 1)
mounts=()
fault=''
rustic() {
    echo "$*" >> "$tmp/calls"
    if [[ $1 == snapshots ]]; then
        case $fault in
            missing) echo '[]' ;;
            partial) printf '[{"snapshots":[{"id":"%s","summary":{"error_count":1}}]}]\n' "$full_id" ;;
            *) printf '[{"snapshots":[{"id":"%s"}]}]\n' "$full_id" ;;
        esac
        return
    fi
    [[ $1 == restore && $2 == --numeric-id && $3 == "$full_id"* ]] || return 1
    if [[ $mode == native ]]; then echo example > "$4/staged"; return; fi
    local dst=${mounts[1]#*,src=}
    dst=${dst%%,*}
    case "$3" in
        *:/source/mail)
            [[ $dst == demo_vmail-vol-1 && $4 == /recovered ]] || return 1
            echo message > "$tmp/volumes/$dst/mail"
            ;;
        *:/source/project|*:/source/exports)
            [[ $4 == "/recovered/${3##*/}" ]] || return 1
            cp -a "$fixture/${3##*/}" "$dst/"
            ;;
        *:/source) touch "$dst/full-restore" ;;
        *) return 1 ;;
    esac
}

docker() {
    local name root archive args="$*"
    case "$1 $2" in
        'compose config')
            jq -n --arg fault "$fault" '
                reduce [["dovecot","vmail","/var/vmail"],["dovecot","crypt","/mail_crypt/"],
                        ["mysql","mysql","/var/lib/mysql/"],["redis","redis","/data/"],
                        ["postfix","postfix","/var/spool/postfix"],["rspamd","rspamd","/var/lib/rspamd/"]][]
                as [$svc,$key,$path] ({name:"demo"};
                    .volumes[$key + "-vol-1"].name = ("demo_" + $key + "-vol-1") |
                    .services[$svc + "-mailcow"].volumes += [{source:($key + "-vol-1"),target:$path,type:"volume"}])
                | if $fault == "external" then .volumes["vmail-vol-1"].external=true else . end'
            ;;
        'ps -aq') if [[ $fault == container ]]; then echo existing; fi ;;
        'volume ls') if [[ $fault == volume ]]; then echo demo_mysql-vol-1; fi ;;
        'volume create')
            name=${!#}
            mkdir "$tmp/volumes/$name"
            printf '%s\n' "${8#*=}" > "$tmp/volumes/$name/marker"
            ;;
        'volume inspect')
            [[ $fault != race ]] && cat "$tmp/volumes/${!#}/marker"
            ;;
        'run --rm')
            [[ $* == *'--network none --read-only'* && $* == *'--numeric-owner --zstd -xf'* ]] || return 1
            archive=${args#*type=bind,src=}; archive=${archive%%,*}
            name=${args#*type=volume,src=}; root=${name#*,dst=/}; name=${name%%,*}
            [[ -d $tmp/volumes/$name && $root == *",volume-nocopy "* ]] || return 1
            tar --zstd --strip-components=1 -C "$tmp/volumes/$name" -xf "$archive"
            ;;
        *) die "Unexpected Docker operation: $1 $2" ;;
    esac
}

reject() {
    if ( "$@" ) > "$tmp/out" 2> "$tmp/err"; then die "Unexpected success: $*"; fi
    [[ -s $tmp/err ]] || die "No diagnostic: $*"
}
mode=native
redeploy_snapshot latest "$tmp/native"
test -f "$tmp/native/staged"
mode=docker
restore_snapshot 00000000 "$tmp/inspection"
test -f "$tmp/inspection/full-restore"
ln -s "$tmp" "$tmp/link"
for path in "$tmp/native" "$tmp/link/sub" "$project/sub" "$state/sub" "$tmp/a,b" relative; do
    reject restore_snapshot latest "$path"
done
reject restore_snapshot invalid "$tmp/unused"
for fault in missing partial container volume external; do
    reject redeploy_snapshot latest "$tmp/rejected-$fault"
done
test ! -e "$tmp/rejected-partial"
fault=''
mv "$archives/.$(uname -m)" "$archives/.other"
reject redeploy_snapshot latest "$tmp/wrong-architecture"
mv "$archives/.other" "$archives/.$(uname -m)"
[[ -z $(ls -A "$tmp/volumes") ]]
: > "$tmp/calls"
redeploy_snapshot latest "$tmp/new"
[[ $(grep -c '^snapshots' "$tmp/calls") == 1 ]]
test -f "$tmp/volumes/demo_vmail-vol-1/mail"
test -f "$tmp/volumes/demo_mysql-vol-1/xtrabackup_checkpoints"
test -f "$tmp/volumes/demo_crypt-vol-1/ecprivkey.pem"
test ! -e "$tmp/new/mail"
mv "$tmp/volumes" "$tmp/first"
mkdir "$tmp/volumes"
fault=race
reject redeploy_snapshot latest "$tmp/volume-race"
test ! -e "$tmp/volumes/demo_crypt-vol-1/ecprivkey.pem"
echo 'Restore tests passed.'
