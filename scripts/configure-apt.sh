#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Register the shared OctoLeo APT source. This script needs no checkout.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
((EUID == 0)) || fail 'Run as root.'
# shellcheck source=/dev/null
source /etc/os-release
case "$ID/$VERSION_ID/$VERSION_CODENAME/$(dpkg --print-architecture)" in
    ubuntu/24.04/noble/amd64|ubuntu/26.04/resolute/amd64|debian/13/trixie/amd64) ;;
    *) fail 'Supported on amd64 Ubuntu 24.04, Ubuntu 26.04 and Debian 13.' ;;
esac
origin=${VDM_PACKAGES_URL:-https://get.vastdevelopmentmethod.com}
origin=${origin%/}
[[ $origin =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail 'Expected an HTTPS registry origin.'
feed=$origin/api/packages/octoleo/debian
pin=D7AACCAC6EDB97EF1906EB46248D29AAC16BBD7F
keyring=/etc/apt/keyrings/vdm-octoleo.gpg
source_file=/etc/apt/sources.list.d/vdm-octoleo.sources
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

check_key() {
    local actual
    actual=$(gpg --no-options --batch --homedir "$work" --with-colons --show-keys "$1" |
        awk -F: '$1=="pub"{p=1} $1=="fpr" && p{print $10; p=0}')
    [[ $actual == "$pin" ]] || fail "Unexpected OctoLeo signing key in $1."
}

# Reuse existing deb822 and one-line feeds, including legacy gitea.list.
# Never rewrite another application's source or introduce a second Signed-By.
signed_by='[Ss]igned-[Bb]y[:=] *(/[^] ]+)'
for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.{list,sources}; do
    [[ -f $file ]] || continue
    sep='\n'
    if [[ $file == *.sources ]]; then sep=''; fi
    entry=$(awk -v RS="$sep" -v feed="$feed" '
        {gsub(/(^|\n)[ \t]*#[^\n]*/, " "); gsub(/[[:space:]]+/, " ")}
        index($0,feed) {print; exit}' "$file")
    [[ -n $entry ]] || continue
    if [[ " $entry " == *" $VERSION_CODENAME "* && ${entry,,} != *trusted=* &&
          ${entry,,} != *"trusted:"* && ${entry,,} != *"enabled: no"* && $entry =~ $signed_by ]]; then
        check_key "${BASH_REMATCH[1]}"
        echo "Reusing the signed OctoLeo source in $file."
        exit 0
    fi
    fail "Review the existing OctoLeo source in $file. No changes made."
done

[[ ! -e $source_file && ! -L $source_file ]] || fail "Refusing to replace $source_file."
if [[ -e $keyring || -L $keyring ]]; then
    check_key "$keyring"
else
    curl --disable -fsSL --proto '=https' --proto-redir '=https' --max-time 60 --retry 2 \
        "$feed/repository.key" -o "$work/key"
    gpg --no-options --batch --homedir "$work" --dearmor -o "$work/key.gpg" "$work/key"
    check_key "$work/key.gpg"
    install -Dm0644 "$work/key.gpg" "$keyring"
fi
cat > "$work/feed" <<EOF
Types: deb
URIs: $feed
Suites: $VERSION_CODENAME
Components: main
Architectures: amd64
Signed-By: $keyring
EOF
install -Dm0644 "$work/feed" "$source_file"
echo "Registered the signed OctoLeo source for $VERSION_CODENAME (amd64)."
