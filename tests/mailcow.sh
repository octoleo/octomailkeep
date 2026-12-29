#!/usr/bin/env bash
# Disposable runner only. The original and recovered checkouts use the same project.
set -euo pipefail
umask 022
[[ $# == 2 && $2 == /* && ${MAIL_TEST_ID:?} =~ ^[a-f0-9]{8,64}$ ]] || exit 2
stack="omk$MAIL_TEST_ID"
unset COMPOSE_PROJECT_NAME COMPOSE_FILE

assert_absent() {
    local resources label="com.docker.compose.project=$stack"
    resources=$(docker ps -aq --filter "label=$label" &&
                docker network ls -q --filter "label=$label" &&
                docker volume ls -q --filter "name=^${stack}_")
    [[ -z $resources ]] || { echo "Found existing resources for $stack" >&2; exit 1; }
}

if [[ $1 == create ]]; then
    assert_absent
    mkdir -- "$2"
    cd "$2"
    # The generator reads @{upstream} even when told to keep the pinned version.
    git init -q
    git remote add origin https://github.com/mailcow/mailcow-dockerized.git
    git fetch -q --depth=1 origin refs/tags/2026-12b:refs/remotes/origin/drill
    git switch -q --track origin/drill
    [[ $(git rev-parse HEAD) == ef59675ebf73b37418dadaa7b2df244c2002649d ]]
    MAILCOW_HOSTNAME="${MAIL_HOST:?}" MAILCOW_TZ=Etc/UTC SKIP_CLAMD=y ENABLE_IPV6=false \
        ./generate_config.sh --dev </dev/null

    # No public listeners, DNS probes, certificate issuance or background mail checks.
    sed -Ei "
        s/^COMPOSE_PROJECT_NAME=.*/COMPOSE_PROJECT_NAME=$stack/
        s/^(HTTPS?_BIND)=.*/\1=127.0.0.1/
        s/^HTTP_PORT=.*/HTTP_PORT=18080/
        s/^HTTPS_PORT=.*/HTTPS_PORT=${MAIL_HTTPS_PORT:?}/
        s/^IMAPS_PORT=.*/IMAPS_PORT=127.0.0.1:${MAIL_IMAP_PORT:?}/
        s/^((SMTP|SMTPS|SUBMISSION|IMAP|POP|POPS|SIEVE)_PORT)=([0-9]+)$/\1=127.0.0.1:\3/
        s/^(SKIP_(LETS_ENCRYPT|UNBOUND_HEALTHCHECK|OLEFY|SOGO|FTS))=.*/\1=y/
        s/^USE_WATCHDOG=.*/USE_WATCHDOG=n/
    " mailcow.conf
    [[ ${MAIL_API_KEY:?} =~ ^[a-zA-Z0-9-]+$ ]]
    printf '\nAPI_KEY=%s\nAPI_ALLOW_FROM=172.22.1.1,127.0.0.1\n' "$MAIL_API_KEY" >>mailcow.conf
    printf '%s\n' "$stack" >.octomailkeep-test
else
    cd "$2"
fi

# Check the actual Compose model before acting, including after the restore.
grep -Fxq "$stack" .octomailkeep-test
docker compose config --format json | jq -e --arg stack "$stack" '
    .name == $stack and all(.services[].ports[]?; .host_ip == "127.0.0.1")
    and all(.volumes[]; .name | startswith($stack + "_"))' >/dev/null
case $1 in
    create) echo "Configured Mailcow 2026-12b for $stack" ;;
    start) docker compose up -d --quiet-pull ;;
    destroy)
        docker compose down --volumes
        assert_absent
        echo "Removed Mailcow containers, network and volumes for $stack"
        ;;
    *) exit 2 ;;
esac
