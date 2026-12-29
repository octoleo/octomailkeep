#!/usr/bin/env bash
# Only run on an isolated GitHub-hosted runner with no existing configuration.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $EUID == 0 && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ! -e /etc/octomailkeep && ! -e /var/lib/octomailkeep ]] || exit 2
lab=$(mktemp -d)
original=$lab/original
export MAIL_HOST=mail.example.test MAIL_DOMAIN=example.test MAIL_HTTPS_PORT=18443 MAIL_IMAP_PORT=11993
export MAIL_TEST_ID MAIL_API_KEY MAILBOX_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
MAIL_TEST_ID=$(openssl rand -hex 8)
MAIL_API_KEY=$(openssl rand -hex 24)
MAILBOX_PASSWORD="Aa1!$(openssl rand -hex 16)"
AWS_ACCESS_KEY_ID=$(openssl rand -hex 10)
AWS_SECRET_ACCESS_KEY=$(openssl rand -hex 24)
for key in "$MAIL_API_KEY" "$MAILBOX_PASSWORD" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY"; do
    echo "::add-mask::$key"
done
server=$(bash tests/storage.sh start)
active=$original
cleanup() {
    kill "$server" 2>/dev/null || :
    if [[ -f $active/.octomailkeep-test ]]; then
        bash tests/mailcow.sh destroy "$active"
    fi
}
trap cleanup EXIT
trap 'if [[ -f $active/docker-compose.yml ]]; then (cd "$active" && docker compose ps -a); fi' ERR

bash tests/mailcow.sh create "$original"
bash tests/mailcow.sh start "$original"
bash tests/mailbox.sh seed
# Give S3 keys only to the interactive wizard. Normal commands must use the encrypted store.
wizard() (
    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
    expect tests/wizard.exp "$1" "$original" "$lab/recovery-key"
)
export -n AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY MAIL_API_KEY
wizard setup
octomailkeep init
octomailkeep backup
octomailkeep verify
snapshot=$(awk '{print $2}' /var/lib/octomailkeep/last-snapshot)
[[ $snapshot =~ ^[0-9a-f]{64}$ ]]
octomailkeep snapshots | grep -F "$snapshot"

# Prove no mail, project files or local backup state can supply the second login.
bash tests/mailcow.sh destroy "$original"
rm -rf -- "$original" /etc/octomailkeep /var/lib/octomailkeep
[[ ! -e $original && ! -e /etc/octomailkeep && ! -e /var/lib/octomailkeep ]]
echo 'Original checkout, volumes, credentials and local staging removed.'
active=$lab/recovered/project
wizard recover
octomailkeep redeploy "$snapshot" "$lab/recovered"
bash tests/mailcow.sh start "$active"
bash tests/mailbox.sh verify
echo 'Mailcow restored from RustFS. All three messages matched over IMAPS.'
