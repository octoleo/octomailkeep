#!/usr/bin/env bash
# Sourced by OctoMailKeep. The caller owns the root check, $etc and die().
# Always stream one JSON object. Never put credential values on command lines.
_omk_json() {
    jq -sce '
        select(length == 1) | .[0] |
        select(type == "object" and
               keys == ["access_key_id", "password", "secret_access_key"] and
               all(.[]; type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
    ' 2>/dev/null
}

_omk_check_store() {
    local file="${etc:?Missing configuration directory}/credentials"
    [[ -d $etc && ! -L $etc && $(stat -c %u:%a -- "$etc") == "$EUID:700" ]] ||
        die "Credential directory must be private (0700) and owned by the current user."
    [[ ! -L $file ]] || die "Refusing a symbolic link for credentials."
    if [[ -e $file ]]; then
        [[ -f $file && $(stat -c %u:%a:%h -- "$file") == "$EUID:600:1" ]] ||
            die "Credentials must be a private regular file (0600) owned by the current user."
    fi
}

# Plain JSON begins with '{'. systemd-creds emits base64, which cannot do so.
_omk_read() {
    if [[ $(head -c 1 -- "$1") == '{' ]]; then
        _omk_json < "$1"
    else
        systemd-creds decrypt --name=octomailkeep - - < "$1" 2>/dev/null | _omk_json
    fi
}

save_secrets() (
    set +ax
    set -o pipefail
    umask 077
    local tmp payload verified
    _omk_check_store
    payload=$(_omk_json) || die "Expected one valid OctoMailKeep credentials object."
    tmp=$(mktemp -- "$etc/.credentials.XXXXXXXX") || die "Cannot stage credentials."
    trap 'rm -f -- "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM

    if [[ ${file_secrets:-false} == true ]]; then
        printf '%s\n' "$payload" > "$tmp" || die "Cannot save file credentials."
    else
        printf '%s\n' "$payload" |
            systemd-creds encrypt --with-key=host --name=octomailkeep - - > "$tmp" 2>/dev/null ||
            die "Host encryption failed. Check systemd-creds or explicitly select --file-secrets."
        [[ -s $tmp && $(head -c 1 -- "$tmp") != '{' ]] || die "Invalid encrypted credentials."
    fi

    # Verify the new file before replacing any prior configuration on this host.
    verified=$(_omk_read "$tmp") || die "Cannot read back the new credentials."
    [[ $verified == "$payload" ]] || die "Credential verification failed."
    mv -fT -- "$tmp" "$etc/credentials" || die "Cannot install credentials."
)

load_secrets() (
    set +ax
    set -o pipefail
    local payload
    _omk_check_store
    [[ -s $etc/credentials ]] || die "Credentials are missing. Run setup first."
    payload=$(_omk_read "$etc/credentials") || die "Cannot read credentials. Check this host's systemd key and credential file."
    printf '%s\n' "$payload"
)
