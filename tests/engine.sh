#!/usr/bin/env bash
# Fake only the CLI boundary. A failure must prevent retention even with set -e.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source lib/config.sh
source lib/engine.sh
die() { echo "$*" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
templates=config
etc=$tmp/settings
state=$tmp/state
work=$state/work
profile=$tmp/test.toml
config=$tmp/settings.json
mkdir "$state" "$etc"
for t in 7d 30d 1mo 1y 168h; do valid_duration "$t"; done
for t in 0 0d 1m 1w -7d 2s ''; do if valid_duration "$t"; then exit 1; fi; done
echo '{"mode":"docker","instance":"test","endpoint":"https://s3.example.org","region":"test",
 "virtual_host":true,"bucket":"example","project":"/opt/mailcow","mail_dir":"","keys_dir":"",
 "exporter":"","time":"02:00","retention":"7d"}' >"$config"
load_config
check_paths
access=test secret='ab"cd\\token' pass=demonstration
credential_json | write_profile
grep -Fqx 'keep-within = "7d"' "$profile"
grep -Fqx 'enable_virtual_host_style = "true"' "$profile"
grep -Fqx 'root = "/octomailkeep/test/"' "$profile"
[[ $(stat -c %a "$profile") == 600 ]]
check_sources() { volume=mail_vol; }
prepare_sources() { mkdir "$work/exports"; }
rustic() {
    echo "$1" >>"$tmp/calls"
    case $1 in
        backup)
            [[ $* == 'backup --json /source' && ${mounts[*]} == *'mail,readonly,volume-nocopy'* ]]
            [[ $fault != partial ]] || exit 3
            printf '{"id":"%064d","label":"octomailkeep","summary":{"total_files_processed":42}}\n' 1 ;;
        ls)
            if [[ $fault == absent ]]; then echo '[]'; else echo '["exports","mail","project"]'; fi ;;
        snapshots|forget|prune|check) : ;;
        *) exit 1 ;;
    esac
}
for fault in partial absent; do
    : >"$tmp/calls"
    set +e
    ( set -e; perform_backup )
    rc=$?
    set -e
    (( rc > 0 ))
    if grep -Eq 'forget|prune' "$tmp/calls"; then exit 1; fi
    test -d "$work/exports"
done
fault=ok
perform_backup
test -s "$state/last-success"
test ! -d "$work"
grep -qx prune "$tmp/calls"
echo 'Retention gate tests passed.'
