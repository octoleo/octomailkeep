#!/usr/bin/env bash
# Globals are assigned by the command driver.
# shellcheck disable=SC2154
# The settings file is data, never sourced as shell code.
valid_duration() {
    [[ $1 =~ ^[1-9][0-9]{0,4}(h|d|mo|y)$ ]]
}

check_paths() {
    local path prefix
    for path in "$project" "$mail_dir" "$keys_dir"; do
        [[ -n $path ]] || continue
        [[ $path == /* && $path != / && $path != *,* && $path == "$(realpath -m -- "$path")" ]] ||
            die "Use a canonical, absolute directory without commas: $path"
        for prefix in "$etc" "$state" /run /dev /proc /sys; do
            [[ $prefix/ != "$path/"* && $path/ != "$prefix/"* ]] ||
                die "Unsafe backup source: $path"
        done
    done
    if [[ $mode == native ]]; then
        [[ -n $project && -n $mail_dir && -n $keys_dir ]] || die 'Native mode needs config, mail and key directories.'
    else
        [[ -n $project && $project != *[[:space:]]* ]] || die 'Mailcow needs a path without spaces.'
    fi
}

load_config() {
    [[ -f $config && ! -L $config && $(stat -c %u:%a "$config") == "$EUID:600" ]] ||
        die 'Need a private configuration. Run octomailkeep setup or recover.'
    jq -e '(.mode == "docker" or .mode == "native") and
        (.instance | test("^[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}$")) and
        (.endpoint | test("^https?://[^/?#@[:space:]]+$")) and
        ((.endpoint | startswith("https://")) or .allow_http == true) and
        (.bucket | test("^[a-zA-Z0-9][a-zA-Z0-9_.-]+$")) and
        (.region | length > 0) and (.virtual_host | type == "boolean") and
        ([.region,.project,.mail_dir,.keys_dir,.exporter,.retention,.time] |
         all(.[]; type == "string" and (test("[[:cntrl:]]") | not)))' "$config" >/dev/null ||
        die 'Invalid settings.'
    mode=$(jq -r .mode "$config")
    project=$(jq -r .project "$config")
    mail_dir=$(jq -r .mail_dir "$config")
    keys_dir=$(jq -r .keys_dir "$config")
    exporter=$(jq -r .exporter "$config")
    retention=$(jq -r .retention "$config")
    clock=$(jq -r .time "$config")
    valid_duration "$retention" || die 'Use a positive duration such as 7d, 1mo or 1y.'
    [[ $clock =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die 'Expected HH:MM.'
}

# Only a real terminal sees the passphrase. No prompts or secrets on stdout.
ask() {
    local input
    printf '%s' "$2" >&4
    IFS= read -r -u 4 input || die 'Input cancelled.'
    printf -v "$1" '%s' "${input:-${3:-}}"
}
hidden() {
    local input
    printf '%s' "$2" >&4
    IFS= read -rs -u 4 input || die 'Input cancelled.'
    printf '\n' >&4
    [[ -n $input ]] || die 'Empty secret.'
    printf -v "$1" '%s' "$input"
}
source_questions() {
    project='' mail_dir='' keys_dir='' exporter=''
    if [[ $mode == docker ]]; then
        ask project 'Absolute Mailcow checkout [/opt/mailcow-dockerized]: ' /opt/mailcow-dockerized
    else
        ask project 'Configuration directory: '
        ask mail_dir 'Mail storage directory: '
        ask keys_dir 'Mail key directory: '
        ask exporter 'State exporter executable (blank for files only): '
        if [[ -z $exporter ]]; then
            ask answer 'No database export. Type FILES to confirm file-only backups: '
            [[ $answer == FILES ]] || die 'Cancelled.'
        fi
    fi
    check_paths
    check_sources
}
source_json() {
    jq -n --arg project "$project" --arg mail_dir "$mail_dir" --arg keys_dir "$keys_dir" \
        --arg exporter "$exporter" '{project:$project, mail_dir:$mail_dir, keys_dir:$keys_dir, exporter:$exporter}'
}
prompt_credentials() {
    hidden access 'S3 access key ID: '
    hidden secret 'S3 secret access key: '
}
credential_json() {
    printf '%s\0%s\0%s' "$access" "$secret" "$pass" |
        jq -Rsc 'split("\u0000") | {access_key_id:.[0],secret_access_key:.[1],password:.[2]}'
}

wizard() {
    local action=$1 instance endpoint bucket region virtual answer access secret pass repeat
    local allow=false original=$config
    [[ ! -e $config && ! -e $etc/credentials ]] || die 'Already configured. Use sources, retention, schedule or rotate-keys.'
    exec 4<>/dev/tty
    ask mode 'Backup mode, docker or native [docker]: ' docker
    [[ $mode == docker || $mode == native ]] || die 'Choose docker or native.'
    ask instance 'Permanent repository name [mailcow]: ' mailcow
    ask endpoint 'S3 API endpoint including https:// (no bucket or path): '
    endpoint=${endpoint%/}
    if [[ $endpoint == http://* ]]; then
        ask answer 'Unencrypted connection. Type PRIVATE only on an isolated network: '
        [[ $answer == PRIVATE ]] || die 'Use HTTPS.'
        allow=true
    fi
    ask bucket 'Existing dedicated bucket [mailcow]: ' mailcow
    ask region 'S3 region [us-east-1]: ' us-east-1
    ask virtual 'Use virtual-host bucket addressing? [y/N]: ' n
    case $virtual in [yY]|yes) virtual=true ;; [nN]|no) virtual=false ;; *) die 'Choose y or n.' ;; esac
    project='' mail_dir='' keys_dir='' exporter='' retention=7d clock=02:00
    if [[ $action == setup ]]; then
        source_questions
        ask retention 'Keep snapshots for 7d, 1mo, 1y or another duration [7d]: ' 7d
        ask clock 'Daily backup time in server local time [02:00]: ' 02:00
    else
        # A replacement server must not silently shorten an existing policy.
        ask retention 'Retention for future backups (enter the original policy, e.g. 7d, 1mo, 1y): '
    fi
    config=$runtime/settings.json
    source_json | jq --arg mode "$mode" --arg instance "$instance" --arg endpoint "$endpoint" \
        --arg bucket "$bucket" --arg region "$region" --arg time "$clock" --arg retention "$retention" \
        --argjson virtual "$virtual" --argjson allow "$allow" \
        '. + {mode:$mode,instance:$instance,endpoint:$endpoint,bucket:$bucket,region:$region,
            time:$time,retention:$retention,virtual_host:$virtual,allow_http:$allow}' >"$config"
    load_config
    check_engine
    printf 'Recovery details: %s, %s, %s, %s, /octomailkeep/%s/, virtual host %s\n' \
        "$mode" "$endpoint" "$region" "$bucket" "$instance" "$virtual" >&4
    prompt_credentials
    if [[ $action == setup ]]; then
        pass=$(openssl rand -hex 32)
        printf '\nSave the recovery details, retention (%s), time (%s) and this passphrase in a separate password manager.\n' "$retention" "$clock" >&4
        printf 'Keep S3 access available independently. The host credential cannot replace this passphrase.\n%s\n' "$pass" >&4
        hidden repeat 'Paste the saved passphrase back to confirm your copy: '
        [[ $pass == "$repeat" ]] || die 'Passphrases differ. Setup cancelled.'
        ask answer 'Type SAVED to confirm your recovery copy is stored off this server: '
        [[ $answer == SAVED ]] || die 'Setup cancelled.'
    else
        hidden pass 'Original Rustic passphrase: '
        credential_json | write_profile
        rustic snapshots
    fi
    credential_json | save_secrets
    install -m 600 "$config" "$original"
    if [[ $action == setup ]]; then
        echo 'Configured. Run octomailkeep init once, then octomailkeep enable.'
    else
        echo 'Repository opened. Restore before configuring sources or enabling cron.'
    fi
}

rotate_keys() {
    local access secret pass
    exec 4<>/dev/tty
    pass=$(load_secrets | jq -er .password)
    prompt_credentials
    credential_json | write_profile
    rustic snapshots --json >/dev/null
    credential_json | save_secrets
    echo 'S3 keys replaced. The Rustic passphrase is unchanged.'
}

set_sources() {
    local answer
    exec 4<>/dev/tty
    source_questions
    source_json | jq -s '.[0] * .[1]' "$config" - >"$config.new"
    mv -f "$config.new" "$config"
    echo 'Sources verified and saved.'
}
