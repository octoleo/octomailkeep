#!/usr/bin/env bash
# No root, network, real credentials or system key are needed.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=/dev/null
source lib/secrets.sh
die() { echo "$*" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
etc=$work/etc
mkdir -m 700 "$etc"
file=$etc/credentials
first='{"access_key_id":"test-key","password":"Test #! $ *","secret_access_key":"sample/private+value="}'
next='{"access_key_id":"next-key","password":"New & test","secret_access_key":"next-fixture"}'

# Mock only the CLI contract, including failed writes and faulty readback.
systemd-creds() {
    case "$*" in
        'encrypt --with-key=host --name=octomailkeep - -')
            case ${fault:-} in
                write) cat >&2; echo partial; return 1 ;;
                clear) cat ;;
                *) base64 ;;
            esac ;;
        'decrypt --name=octomailkeep - -')
            case ${fault:-} in
                read) base64 -d; return 1 ;;
                corrupt) cat >/dev/null; echo "$first" ;;
                *) base64 -d ;;
            esac ;;
        *) return 1 ;;
    esac
}

reject() {
    if "$@" > "$work/out" 2> "$work/error"; then die "Unexpected success: $1"; fi
    [[ ! -s $work/out ]] || die "Data emitted on failure"
    if grep -qE '(test-key|next-key|next-fixture|sample/private)' "$work/error"; then
        die "Credential in error output"
    fi
    ! compgen -G "$etc/.credentials.*" >/dev/null || die "Leftover staging file"
}

reject load_secrets
save_secrets <<< "$first"
[[ $(stat -c %a "$file") == 600 && $(load_secrets) == "$first" ]]
if grep -Fq test-key "$file"; then die "Unexpected plaintext"; fi
cp "$file" "$work/original"
for fault in write clear corrupt read; do
    reject save_secrets <<< "$next"
    cmp "$file" "$work/original"
done
fault="read"
reject load_secrets
unset fault
for data in '' 'bad' '{}' "$first $next" "${next/next-key/}" "${first/test-key/line\\nfeed}"; do
    reject save_secrets <<< "$data"
done
cmp "$file" "$work/original"
file_secrets=true reject save_secrets <<< "{}"
cmp "$file" "$work/original"
save_secrets <<< "$next"
[[ $(load_secrets) == "$next" ]]

chmod 644 "$file"
reject load_secrets
chmod 600 "$file"
chmod 755 "$etc"
reject save_secrets <<< "$first"
chmod 700 "$etc"
mv "$file" "$work/previous"
ln -s "$work/previous" "$file"
reject load_secrets
reject save_secrets <<< "$first"
rm -- "$file"

file_secrets=true fault="write" save_secrets <<< "$first"
[[ $(stat -c %a "$file") == 600 && $(cat "$file") == "$first" ]]
[[ $(load_secrets) == "$first" ]]
save_secrets <<< "$next"
[[ $(load_secrets) == "$next" ]]
echo "Credential tests passed"
