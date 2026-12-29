#!/usr/bin/env bash
# Disposable x86-64 Ubuntu runners only. Checksums come from the upstream releases.
set -euo pipefail
umask 077
dir=$(mktemp -d)
cd "$dir"
trap 'rm -rf -- "$dir"' EXIT

fetch() {
    curl -fsSL --retry 3 --max-time 180 "https://github.com/$1" -o "$2"
    printf '%s  %s\n' "$3" "$2" | sha256sum --check --status
}

[[ ${1:-} == start ]] || { echo "Usage: tests/storage.sh start" >&2; exit 2; }

# Extract just the server. Do not install a system service on the runner.
fetch rustfs/rustfs/releases/download/1.1.0/rustfs-linux-x86_64-gnu-v1.1.0.deb \
    rustfs.deb a8a36ec76297b852d129b32558c61209c8beec77ec23e64d59c331b876471e02
dpkg-deb --fsys-tarfile rustfs.deb | tar --no-same-owner -xf - ./usr/bin/rustfs
rm rustfs.deb
mkdir data logs
printf '%s' "${AWS_ACCESS_KEY_ID:?}" >access
printf '%s' "${AWS_SECRET_ACCESS_KEY:?}" >secret
env -i PATH=/usr/bin:/bin HOME="$PWD" RUSTFS_CONSOLE_ENABLE=false RUSTFS_REGION=us-east-1 \
    RUSTFS_OBS_LOG_DIRECTORY="$PWD/logs" RUSTFS_ACCESS_KEY_FILE="$PWD/access" RUSTFS_SECRET_KEY_FILE="$PWD/secret" \
    ./usr/bin/rustfs server --address 127.0.0.1:19121 --console-address 127.0.0.1:19122 "$PWD/data" \
    </dev/null >server.log 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || :; rm -rf -- "$dir"' EXIT
for _ in {1..45}; do
    kill -0 "$pid"
    if curl --noproxy '*' -sI --max-time 2 http://127.0.0.1:19121/health >/dev/null; then break; fi
    sleep 1
done
printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" |
    curl --noproxy '*' -fsS --max-time 15 --config - --aws-sigv4 'aws:amz:us-east-1:s3' \
        -o /dev/null -X PUT http://127.0.0.1:19121/mail-test
# The caller stops this process. The private data directory dies with the runner.
trap - EXIT
echo "$pid"
