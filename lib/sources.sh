#!/usr/bin/env bash
# Source discovery and staging. The driver owns the lock and private work tree.

has_payload() {
    [[ -d $1 && -n $(find "$1" -type f -readable -size +0c -print -quit) ]]
}

check_sources() {
    local service id stack
    local -A ids=()
    case ${mode:?} in
        native)
            [[ -d ${mail_dir:?} && -n $(find "$mail_dir" -mindepth 1 -print -quit) ]] ||
                die 'Mail directory unavailable or empty.'
            has_payload "${project:?}" || die 'No readable configuration files.'
            has_payload "${keys_dir:?}" || die 'No readable key files.'
            if [[ -n ${exporter:-} ]]; then
                [[ $exporter == /* && -f $exporter && -x $exporter ]] ||
                    die 'The state exporter must be an absolute path to an executable file.'
            fi
            return 0
            ;;
        docker) ;;
        *) die 'Unknown source mode.' ;;
    esac

    [[ -x $project/helper-scripts/backup_and_restore.sh && -s $project/mailcow.conf &&
       -s $project/.env && -s $project/docker-compose.yml ]] || die 'Mailcow checkout unavailable.'
    for service in dovecot redis mysql; do
        id=$(cd "$project" && docker compose ps -q "$service-mailcow") ||
            die 'Cannot query Mailcow services.'
        [[ -n $id && $id != *$'\n'* ]] || die "Expected one running $service-mailcow container."
        ids[$service]=$id
    done
    # The Mailcow helper looks up Redis across all projects on this daemon.
    id=$(docker inspect -f '{{.Id}}' "${ids[redis]}") || die 'Cannot inspect Mailcow Redis.'
    [[ -n $id && $(docker ps --no-trunc -qf name=redis-mailcow) == "$id" ]] ||
        die 'Missing or ambiguous Mailcow Redis container.'
    stack=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "${ids[dovecot]}")
    volume=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/vmail"}}{{.Name}}{{end}}{{end}}' "${ids[dovecot]}")
    [[ -n $stack && $volume == "${stack}_vmail-vol-1" ]] ||
        die 'Expected the standard Mailcow vmail volume.'
    docker volume inspect "$volume" >/dev/null || die 'Mail volume unavailable.'
}

# Mailcow 2026-12b exports the five state archives. Rustic reads live vmail
# directly from the read-only volume, avoiding a second copy of every message.
prepare_mailcow() {
    local log="${state:?}/mailcow.log"
    # The helper requires 0755 on its output directory. Its parent stays 0700.
    mkdir -m 0755 -- "${work:?}/exports" || die 'Cannot create a fresh export directory.'
    (
        cd "$project" && MAILCOW_BACKUP_LOCATION="$work/exports" THREADS=1 \
            ./helper-scripts/backup_and_restore.sh backup crypt redis rspamd postfix mysql
    ) </dev/null >"$log" 2>&1 || die "Mailcow export failed. See $log."
    # This helper does not propagate the status of redis-cli SAVE.
    grep -Fxq OK "$log" || die 'Redis SAVE was not acknowledged.'
    validate_exports "$project" "$work/exports"
}

# Validate a newly staged or restored export without sourcing its configuration.
validate_exports() (
    local source_project=$1 exports=$2 dir name root archive file log="$state/mailcow.log"
    shopt -s dotglob nullglob
    [[ -d $source_project && ! -L $source_project && -d $exports && ! -L $exports ]] ||
        die 'Expected real project and export directories.'
    set -- "$exports"/*
    [[ $# == 1 && ${1##*/} == mailcow-* && -d $1 && ! -L $1 ]] || die 'Missing or ambiguous Mailcow export.'
    dir=$1
    # Reject unexpected files that could override the helper's restore choices.
    set -- "$dir"/*
    [[ $# == 7 ]] || die 'Expected five archives, configuration and an architecture marker.'
    for file in "$@" "$source_project/mailcow.conf"; do
        [[ -f $file && ! -L $file ]] || die 'Expected regular Mailcow export files.'
    done
    [[ -f $dir/.$(uname -m) ]] || die 'Missing or incompatible architecture marker.'
    [[ -s $dir/mailcow.conf ]] || die 'Mailcow configuration export is empty.'
    cmp -s "$source_project/mailcow.conf" "$dir/mailcow.conf" || die 'Mailcow configuration copy did not match.'
    for name in crypt redis rspamd postfix mariadb; do
        root=$name
        [[ $name != mariadb ]] || root=backup_mariadb
        archive=$dir/backup_$name.tar.zst
        # List original names without extracting. Only the expected root is valid.
        LC_ALL=C tar --numeric-owner --ignore-zeros --zstd -Ptvf "$archive" 2>>"$log" |
            awk -v prefix="$root/" '
                /[[:space:]\/]\.\.([[:space:]\/]|$)/ { exit 1 }
                { sub(/^\//, "", $6); if (index($6, prefix) != 1) exit 1 }
                $1 ~ /^l/ && ($7 != "->" || $8 ~ /^\//) { exit 1 }
                $1 ~ /^h/ { sub(/^\//, "", $9); if (index($9, prefix) != 1) exit 1 }
                $1 ~ /^-/ && $3 > 0 && NF == 6 { print $6 }
                END { if (NR == 0) exit 1 }
            ' >"$work/$name.list" || die "Missing or invalid $name archive."
    done
    grep -Fxq crypt/ecprivkey.pem "$work/crypt.list" || die 'Missing mail private key.'
    grep -Fxq crypt/ecpubkey.pem "$work/crypt.list" || die 'Missing mail public key.'
    grep -Fxq redis/dump.rdb "$work/redis.list" || die 'Missing Redis dump.'
    grep -Fxq backup_mariadb/xtrabackup_checkpoints "$work/mariadb.list" || die 'Missing database checkpoints.'
)

prepare_sources() {
    if [[ $mode == docker ]]; then
        prepare_mailcow
        return
    fi
    mkdir -m 0700 -- "$work/exports" || die 'Cannot create a fresh export directory.'
    if [[ -n ${exporter:-} ]]; then
        "$exporter" "$work/exports" </dev/null >"$state/exporter.log" 2>&1 ||
            die "State export failed. See $state/exporter.log."
        has_payload "$work/exports" || die 'The state exporter produced no data.'
    else
        printf '%s\n' 'Native file backup only. No database or state exporter configured.' >"$work/exports/manifest.txt"
    fi
}
