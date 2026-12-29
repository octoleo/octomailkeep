#!/usr/bin/env bash
# Resolve "latest" once, even for the three separate reads during a redeploy.
_omk_restore_id() {
    [[ $1 == latest || $1 =~ ^[0-9a-fA-F]{8,64}$ ]] || die 'Use latest or a snapshot ID (8 to 64 hex digits).'
    # Rustic still makes a snapshot when some files could not be read (exit 3).
    rustic snapshots --json "${1,,}" |
        jq -er '[.[] | (.snapshots // [.])[]] | select(length == 1) | .[0]
            | select((.summary.error_count // 0) == 0)
            | .id | select(test("^[a-f0-9]{64}$"))' ||
        die 'Missing, ambiguous or incomplete snapshot. Select a complete snapshot ID.'
}

_omk_restore_dir() {
    local dest=$1 path
    [[ $dest == /* && $dest != *[[:cntrl:]]* && ! -e $dest && ! -L $dest &&
       $(realpath -m -- "$dest") == "$dest" ]] || die 'Provide a new absolute directory with no symlinks.'
    if [[ ${mode:?} == docker && ( $dest == *,* || $dest == *[[:space:]]* ) ]]; then
        die 'Use a Docker restore path without spaces or commas.'
    fi
    for path in /etc/octomailkeep /var/lib/octomailkeep /var/lib/docker /run /proc /dev /sys \
                "${etc:-}" "${state:-}" "${project:-}" "${mail_dir:-}" "${keys_dir:-}"; do
        [[ -z $path || $dest/ != "$path/"* ]] || die 'Refusing to restore into a protected or active path.'
    done
    mkdir -m 0700 -- "$dest" || die 'Cannot create the new restore directory. Check its parent.'
}

restore_snapshot() {
    local id dest=$2
    id=$(_omk_restore_id "$1") || die 'Cannot resolve snapshot.'
    _omk_restore_dir "$dest"
    if [[ $mode == native ]]; then
        rustic restore --numeric-id "$id" "$dest" || die 'Incomplete native restore.'
    else
        mounts=(--mount "type=bind,src=$dest,dst=/recovered")
        rustic restore --numeric-id "$id:/source" /recovered || die 'Incomplete Docker restore.'
    fi
    printf 'Restored %s under %s. No services started.\n' "$id" "$dest"
}

# Only support the six standard, locally managed Mailcow data volumes.
_omk_compose_name() (
    cd "$1" || exit 1
    unset COMPOSE_PROJECT_NAME COMPOSE_FILE
    [[ -s mailcow.conf && ! -L mailcow.conf && .env -ef mailcow.conf &&
       -s docker-compose.yml && ! -L docker-compose.yml ]] || exit 1
    docker compose config --format json 2>/dev/null |
        jq -er '. as $c | .name as $p |
            select($p | test("^[a-z0-9][a-z0-9_-]*$")) |
            select(all(.volumes | to_entries[];
                .value.name == ($p + "_" + .key) and (.value.external | not)
                and (.value.driver // "local") == "local" and (.value.driver_opts // {}) == {})) |
            select(all([
                ["dovecot","vmail","/var/vmail"], ["dovecot","crypt","/mail_crypt"],
                ["postfix","postfix","/var/spool/postfix"], ["rspamd","rspamd","/var/lib/rspamd"],
                ["redis","redis","/data"], ["mysql","mysql","/var/lib/mysql"]
            ][]; . as [$service,$key,$target] |
                ($c.volumes | has($key + "-vol-1")) and
                any($c.services[$service + "-mailcow"].volumes[];
                    .type == "volume" and .source == ($key + "-vol-1") and
                    (.target | rtrimstr("/")) == $target))) | $p'
)

_omk_empty_stack() {
    local existing label="com.docker.compose.project=$1"
    existing=$(docker ps -aq --filter "label=$label" &&
               docker volume ls -q --filter "label=$label" &&
               docker volume ls -q --filter "name=^${1}_") || die 'Cannot query the Docker daemon.'
    [[ -z $existing ]] || die "Docker project $1 already exists. Use an empty server."
}

_omk_new_volume() {
    local name=${1}_${2}-vol-1 marker key=org.octoleo.octomailkeep.restore
    # Docker can silently return an existing volume. Require our unique label before writing.
    marker=$(cat /proc/sys/kernel/random/uuid) || die 'Cannot mark new volume.'
    docker volume create --label "com.docker.compose.project=$1" --label "com.docker.compose.volume=$2-vol-1" \
        --label "$key=$marker" "$name" >/dev/null || die "Cannot create $name."
    [[ $(docker volume inspect -f "{{index .Labels \"$key\"}}" "$name") == "$marker" ]] ||
        die "Cannot prove that $name is new. Stopping."
}

redeploy_snapshot() {
    local id dest=$2 stack part root archive dir
    if [[ $mode == native ]]; then
        restore_snapshot "$1" "$dest"
        echo 'Review the staged paths, import state using your native restore procedure, then start services manually.'
        return
    fi
    # shellcheck disable=SC2034  # validate_exports writes archive checks here.
    local work=${runtime:?}
    id=$(_omk_restore_id "$1") || die 'Cannot resolve snapshot.'
    _omk_restore_dir "$dest"
    mounts=(--mount "type=bind,src=$dest,dst=/recovered")
    for part in project exports; do
        rustic restore --numeric-id "$id:/source/$part" "/recovered/$part" || die "Incomplete restore of $part."
    done
    stack=$(_omk_compose_name "$dest/project") || die 'Expected a standard Mailcow Compose project.'
    _omk_empty_stack "$stack"
    validate_exports "$dest/project" "$dest/exports" || die "Invalid Mailcow export."
    set -- "$dest"/exports/mailcow-*
    dir=$1
    echo "Creating new volumes for $stack. On error, leave services stopped and inspect partial volumes."
    for part in crypt redis rspamd postfix mysql; do
        root=$part archive=$part
        if [[ $part == mysql ]]; then root=backup_mariadb archive=mariadb; fi
        _omk_new_volume "$stack" "$part"
        docker run --rm --network none --read-only --security-opt no-new-privileges \
            --mount "type=bind,src=$dir/backup_$archive.tar.zst,dst=/archive.tar.zst,readonly" \
            --mount "type=volume,src=${stack}_$part-vol-1,dst=/$root,volume-nocopy" \
            --workdir / ghcr.io/mailcow/backup:latest /bin/tar --numeric-owner --zstd -xf /archive.tar.zst ||
            die "Incomplete restore of $part. Keep services stopped."
    done
    _omk_new_volume "$stack" vmail
    # shellcheck disable=SC2034  # Read by the driver's rustic() wrapper.
    mounts=(--mount "type=volume,src=${stack}_vmail-vol-1,dst=/recovered,volume-nocopy")
    rustic restore --numeric-id "$id:/source/mail" /recovered || die 'Incomplete mail restore. Keep services stopped.'
    printf 'Restored %s. Review the configuration before starting Mailcow.\ncd %q && sudo docker compose up -d\n' "$id" "$dest/project"
}
