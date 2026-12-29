#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Publish the exact assets already verified against the GitHub release manifest.
set +x
set -euo pipefail
umask 077
export -n VDM_PACKAGES_USER VDM_PACKAGES_TOKEN
fail() { echo "$*" >&2; exit 1; }
[[ $# == 3 && $2 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    fail "Usage: $0 debian|arch VERSION ASSET_DIR"
origin=${VDM_PACKAGES_URL:-https://get.vastdevelopmentmethod.com}
origin=${origin%/}
[[ $origin =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail 'Expected an HTTPS registry origin.'
feed=$origin/api/packages/octoleo/$1
version=$2-1
case $1 in
    debian)
        name=octomailkeep_${version}_amd64.deb
        pin=D7AACCAC6EDB97EF1906EB46248D29AAC16BBD7F ;;
    arch)
        name=octomailkeep-${version}-x86_64.pkg.tar.zst
        pin=9F70826316A330DF60F9BE137AB324B5F4FA3EC1 ;;
    *) fail 'Expected debian or arch.' ;;
esac
asset=$3/$name
[[ -s $asset && ! -L $asset ]] || fail "Missing release asset $name."
digest=$(sha256sum < "$asset")
digest=${digest%% *}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
http=(--silent --show-error --proto '=https' --connect-timeout 15 --max-time 180 --write-out '%{http_code}')
get() {
    curl --disable "${http[@]}" --location --proto-redir '=https' --retry 2 --output "$2" "$1"
}

# A lost PUT response or HTTP 409 can mean the immutable package already exists.
# Retry anonymous reads only. Never follow a redirect with the upload credentials.
publish() {
    local url=$1 status delay
    status=$(get "$url" "$tmp/package")
    if [[ $status == 404 ]]; then
        : "${VDM_PACKAGES_USER:?Missing publishing user}" "${VDM_PACKAGES_TOKEN:?Missing publishing token}"
        status=$(printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$VDM_PACKAGES_USER" "$VDM_PACKAGES_TOKEN" | base64 -w0)" |
            curl --disable "${http[@]}" --header @- --upload-file "$asset" --output /dev/null "$2") || status=000
        case $status in 201|409|000|5??) ;; *) fail "Upload failed (HTTP $status)." ;; esac
        for delay in 0 1 2 4 8 16; do
            sleep "$delay"
            status=$(get "$url" "$tmp/package") || status=000
            [[ $status != 200 ]] || break
        done
    fi
    [[ $status == 200 ]] || fail "Package unavailable at $url (HTTP $status)."
    cmp -s "$asset" "$tmp/package" || fail "Conflicting package at $url. The existing bytes were retained."
    printf '%s  %s\n' "$digest" "$url"
}

# Gitea uses separate public signing keys for its APT and Arch registries.
[[ $(get "$feed/repository.key" "$tmp/key") == 200 ]] || fail 'Registry signing key unavailable.'
gpg_cmd=(gpg --no-options --batch --homedir "$tmp" --no-auto-key-retrieve --no-default-keyring --keyring "$tmp/key.gpg")
"${gpg_cmd[@]}" --dearmor --output "$tmp/key.gpg" "$tmp/key"
actual=$("${gpg_cmd[@]}" --with-colons --list-keys | awk -F: '$1=="pub"{p=1} $1=="fpr" && p{print $10; p=0}')
[[ $actual == "$pin" ]] || fail 'Unexpected registry signing key.'

if [[ $1 == arch ]]; then
    tar -xOf "$asset" .PKGINFO >"$tmp/info"
    for field in 'pkgname = octomailkeep' "pkgver = $version" 'arch = x86_64'; do
        grep -Fxq "$field" "$tmp/info" || fail "Missing Arch field: $field"
    done
    url=$feed/octoleo/x86_64/$name
    publish "$url" "$feed/octoleo"
    for delay in 0 1 2 4 8 16; do
        sleep "$delay"
        if [[ $(get "$url.sig" "$tmp/package.sig") == 200 ]]; then
            "${gpg_cmd[@]}" --verify "$tmp/package.sig" "$tmp/package"
            exit 0
        fi
    done
    fail 'Arch package signature unavailable.'
fi

[[ $(dpkg-deb -f "$asset" Package) == octomailkeep && $(dpkg-deb -f "$asset" Version) == "$version" &&
   $(dpkg-deb -f "$asset" Architecture) == amd64 ]] || fail 'Wrong Debian package metadata.'
for suite in noble resolute trixie; do
    pool=$feed/pool/$suite/main
    publish "$pool/$name" "$pool/upload"
    [[ $(get "$feed/dists/$suite/InRelease" "$tmp/InRelease") == 200 ]] || fail "Missing signed $suite index."
    "${gpg_cmd[@]}" --verify "$tmp/InRelease"
done
