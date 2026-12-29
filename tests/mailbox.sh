#!/usr/bin/env bash
# Exercise the public Mailcow API and IMAPS on the disposable runner.
set +x
set -euo pipefail
umask 077
case ${1:-} in seed|verify) phase=$1 ;; *) echo "Usage: $0 seed|verify" >&2; exit 2 ;; esac
: "${MAILBOX_PASSWORD:?}" "${MAIL_TEST_ID:?}" "${MAIL_HOST:?}" "${MAIL_DOMAIN:?}"
[[ $MAIL_TEST_ID =~ ^[a-zA-Z0-9_-]+$ && $MAIL_DOMAIN =~ ^[a-zA-Z0-9.-]+$ ]]
address=probe@$MAIL_DOMAIN
inbox="imaps://$MAIL_HOST:${MAIL_IMAP_PORT:?}/INBOX"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# Mailcow generates a self-signed certificate. Pin every connection to loopback.
local_curl() {
    local port=$1
    shift
    curl --disable --fail --silent --show-error --insecure --noproxy '*' \
        --connect-timeout 4 --max-time 15 --resolve "$MAIL_HOST:$port:127.0.0.1" "$@"
}
api() {
    local_curl "$MAIL_HTTPS_PORT" "https://$MAIL_HOST:$MAIL_HTTPS_PORT/api/v1/$1" \
        --header @<(printf 'X-API-Key: %s\n' "$MAIL_API_KEY") "${@:2}"
}
api_ready() {
    api get/domain/all | jq -e 'type == "array" or . == {}' >/dev/null
}
create() {
    api "add/$1" --header 'Content-Type: application/json' --data-binary @- |
        jq -e 'if type == "array" then . else [.] end |
            any(.type == "success") and all(.type != "danger" and .type != "error")' >/dev/null ||
        { echo "Mailcow could not create the test $1." >&2; exit 1; }
}
imap() {
    local_curl "$MAIL_IMAP_PORT" --config <(jq -nr --arg user "$address" \
        '"user = " + (($user + ":" + env.MAILBOX_PASSWORD) | @json)') "$@"
}
wait_for() {
    local deadline=$((SECONDS + 240))
    echo "Waiting for $1"
    until "${@:2}" >/dev/null 2>&1; do
        if (( SECONDS >= deadline )); then echo "$1 did not become ready." >&2; exit 1; fi
        sleep 5
    done
}

if [[ $phase == seed ]]; then
    : "${MAIL_API_KEY:?}" "${MAIL_HTTPS_PORT:?}"
    wait_for 'Mailcow API' api_ready
    jq -n '{domain:env.MAIL_DOMAIN, active:1, mailboxes:5, aliases:5,
        defquota:32, maxquota:64, quota:256, restart_sogo:0}' | create domain
    jq -n '{domain:env.MAIL_DOMAIN, local_part:"probe", name:"Recovery test", active:1,
        password:env.MAILBOX_PASSWORD, password2:env.MAILBOX_PASSWORD,
        quota:32, force_pw_update:0, force_tfa:0, imap_access:1}' | create mailbox
fi

wait_for 'IMAP mailbox login' imap "$inbox" --request 'UID SEARCH ALL'
for number in 1 2 3; do
    id="<recovery-$MAIL_TEST_ID-$number@$MAIL_DOMAIN>"
    printf '%s\r\n' "From: sender@$MAIL_DOMAIN" "To: $address" "Message-ID: $id" \
        "Subject: Recovery test $number" 'Date: Mon, 1 Jan 2024 12:00:00 +0000' \
        '' "Test run $MAIL_TEST_ID" "Message $number" > "$tmp/expected"
    if [[ $phase == seed ]]; then imap "$inbox" --upload-file "$tmp/expected"; fi
    result=$(imap "$inbox" --request "UID SEARCH HEADER Message-ID \"$id\"" | tr -d '\r')
    [[ $result =~ ^\*\ SEARCH\ ([1-9][0-9]*)$ ]] ||
        { echo "Expected exactly one copy of message $number." >&2; exit 1; }
    imap "$inbox/;UID=${BASH_REMATCH[1]}" --output "$tmp/actual"
    cmp "$tmp/expected" "$tmp/actual"
    echo "$phase: IMAP message $number matched byte for byte."
done
