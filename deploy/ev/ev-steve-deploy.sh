#!/bin/bash
# Deploys SteVe on the EV charger VM. Installed there as /usr/local/sbin/ev-steve-deploy, owned by root;
# after changing this file, install it again by hand:
#   sudo install -o root -g root -m 755 /opt/ev/steve/deploy/ev/ev-steve-deploy.sh /usr/local/sbin/ev-steve-deploy
#
# The GitHub Actions key can run only this script (forced command in authorized_keys).
#
#   ev-steve-deploy check           show what is running, change nothing
#   ev-steve-deploy backup          back up the SteVe database
#   ev-steve-deploy <commit sha>    deploy a commit of the ev-prod branch
#
# The repository's Actions logs are public, so build output and SteVe logs stay on the VM.
set -euo pipefail

BRANCH=ev-prod
BASE=/opt/ev
SRC=$BASE/steve
BACKUPS=/var/backups/steve
LOG=/var/log/ev-steve-deploy.log
URL=http://127.0.0.1:8180/steve/manager/signin

umask 077
say() { echo "$(date -u +%T) $*"; }
compose() { docker compose --project-directory "$BASE" -f "$BASE/docker-compose.yml" "$@"; }
in_db() { compose exec -T steve-db sh -c "$1"; }

active_sessions() {
  in_db 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -N -usteve stevedb -e "
    SELECT COUNT(*) FROM transaction_start s
    LEFT JOIN transaction_stop p ON p.transaction_pk = s.transaction_pk
    WHERE p.transaction_pk IS NULL"' </dev/null
}

backup() {
  mkdir -p "$BACKUPS"
  local file
  file=$BACKUPS/stevedb-$(date -u +%Y%m%dT%H%M%SZ).sql.gz
  in_db 'MYSQL_PWD="$MYSQL_PASSWORD" mysqldump -usteve --single-transaction --no-tablespaces stevedb' </dev/null | gzip > "$file"
  zcat "$file" | tail -n 1 | grep -q "Dump completed" || { say "backup is incomplete: $file"; return 1; }
  say "backup: $file ($(stat -c %s "$file") bytes)"
}

# The container builds SteVe when it starts, so this covers the build too.
wait_until_up() {
  local i
  for i in $(seq 1 60); do
    sleep 10
    if curl -fsS -o /dev/null --max-time 5 "$URL" 2>/dev/null; then say "SteVe is up"; return 0; fi
    [ $((i % 3)) -ne 0 ] || say "waiting for SteVe to build and start"
  done
  return 1
}

# /code is an anonymous volume holding the source: remove it with the container, or the old source is reused.
start_steve() {
  compose rm -sfv steve >>"$LOG" 2>&1 &&
    compose up -d --no-deps steve >>"$LOG" 2>&1 &&
    wait_until_up
}

deploy() {
  local sha=$1 old
  cd "$SRC"
  git fetch -q origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
  git merge-base --is-ancestor "$sha" "origin/$BRANCH" || { say "$sha is not on $BRANCH"; exit 1; }
  old=$(git rev-parse HEAD)

  if [ "$(active_sessions)" != 0 ]; then
    say "a charging session is active, not deploying; re-run this job when it has ended"
    exit 1
  fi
  backup

  say "deploying ${sha:0:8} (now running ${old:0:8})"
  git checkout -q --detach "$sha"
  if ! compose build steve >>"$LOG" 2>&1; then
    git checkout -q --detach "$old"
    say "image build failed, SteVe was not touched; see $LOG on the VM"
    exit 1
  fi
  if start_steve; then
    say "deployed ${sha:0:8}"
    return
  fi

  say "${sha:0:8} did not start, going back to ${old:0:8}"
  compose logs --no-color --tail 500 steve >>"$LOG" 2>&1 || true
  git checkout -q --detach "$old"
  compose build steve >>"$LOG" 2>&1 || true
  if start_steve; then say "back on ${old:0:8}; see $LOG on the VM"; else say "SteVe is DOWN; see $LOG on the VM"; fi
  exit 1
}

[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
exec 9>/run/ev-steve-deploy.lock
flock -n 9 || { say "another deploy is running"; exit 1; }

arg=${1:-}
if [ "$arg" = check ]; then
  say "running $(git -C "$SRC" rev-parse --short=8 HEAD), active charging sessions: $(active_sessions)"
elif [ "$arg" = backup ]; then
  backup
elif [[ $arg =~ ^[0-9a-f]{40}$ ]]; then
  deploy "$arg"
else
  echo "usage: ev-steve-deploy check | backup | <40-character commit sha>"
  exit 2
fi
