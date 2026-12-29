#!/usr/bin/env bash
# Globals are assigned by the command driver.
# shellcheck disable=SC2154
# Use the same Rustic release and repository format in both modes.
image=ghcr.io/rustic-rs/rustic:v0.12.1
mounts=()

check_engine() {
    if [[ $mode == docker ]]; then
        docker compose version >/dev/null
        docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
    else
        local version
        version=$(command rustic --version | awk '{sub(/^v/,"",$2);print $2}')
        [[ -n $version && $(printf '%s\n' 0.12.1 "$version" | sort -V | head -1) == 0.12.1 ]] ||
            die 'Install Rustic CLI 0.12.1 or newer.'
    fi
}

# Input is a JSON credential object on a pipe. jq escapes TOML strings.
# Keep the rendered profile out of the checkout, command line and environment.
write_profile() {
    cat "$templates/rustic.toml" > "$profile"
    jq -er --slurpfile settings "$config" '
        $settings[0] as $c |
        "host = \($c.instance|@json)",
        "[forget]",
        "filter-hosts = [\($c.instance|@json)]",
        "filter-labels = [\"octomailkeep\"]",
        "group-by = \"host,label,paths\"",
        "keep-within = \($c.retention|@json)",
        "[repository]",
        "repository = \"opendal:s3\"",
        "no-cache = true",
        "password = \(.password|@json)",
        "[repository.options]",
        "root = \(("/octomailkeep/" + $c.instance + "/")|@json)",
        "endpoint = \($c.endpoint|@json)",
        "region = \($c.region|@json)",
        "bucket = \($c.bucket|@json)",
        "enable_virtual_host_style = \($c.virtual_host|tostring|@json)",
        "disable_ec2_metadata = \"true\"",
        "access_key_id = \(.access_key_id|@json)",
        "secret_access_key = \(.secret_access_key|@json)"
    ' >> "$profile"
    chmod 0600 "$profile"
}

rustic() {
    if [[ $mode == docker ]]; then
        # The minimal image has no host user database or local timezone.
        docker run --rm --pull=never --read-only --security-opt no-new-privileges --env TZ=UTC0 \
            --mount "type=bind,src=$profile,dst=/run/octomailkeep.toml,readonly" \
            "${mounts[@]}" "$image" -P /run/octomailkeep.toml --log-level error "$@"
    else
        env -i PATH="$PATH" HOME="$runtime" TZ=UTC rustic -P "$profile" "$@"
    fi
}

# A partial read exits with status 3. Any failed stage stops retention.
perform_backup() {
    local id path
    local -a paths
    check_paths
    check_sources
    rustic snapshots --json >/dev/null
    # Keep a single failed workspace separate from the next snapshot.
    if [[ -e $work ]]; then
        rm -rf -- "${state:?}/failed"
        mv -T "$work" "$state/failed"
    fi
    mkdir -m 0700 "$work"
    prepare_sources
    if [[ $mode == docker ]]; then
        mounts=(
            --mount "type=bind,src=$project,dst=/source/project,readonly"
            --mount "type=volume,src=${volume:?},dst=/source/mail,readonly,volume-nocopy"
            --mount "type=bind,src=$work/exports,dst=/source/exports,readonly"
        )
        paths=(/source)
    else
        paths=("$project" "$mail_dir" "$keys_dir" "$work/exports")
    fi
    rustic backup --json "${paths[@]}" > "$work/result.json"
    mounts=()
    id=$(jq -er 'select(.label == "octomailkeep" and (.summary.error_count // 0) == 0
        and .summary.total_files_processed > 0) | .id | select(test("^[a-f0-9]{64}$"))' "$work/result.json")
    if [[ $mode == docker ]]; then
        rustic ls --json "$id:/source" | jq -e 'sort == ["exports","mail","project"]' >/dev/null
        paths=(/source/mail /source/exports /source/project)
    fi
    for path in "${paths[@]}"; do
        rustic ls --json "$id:$path" | jq -e 'length > 0' >/dev/null
    done
    printf '%s %s\n' "$(date -Is)" "$id" | tee "$state/last-snapshot"
    rm -rf -- "${work:?}" "${state:?}/failed"
    rustic forget
    rustic prune
    if [[ $(date +%u) == 7 ]]; then rustic check; fi
    date -Is > "$state/last-success"
}
