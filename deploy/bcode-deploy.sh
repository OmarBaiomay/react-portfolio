#!/usr/bin/env bash
# Deploy B-Code on arena-vps to one exact commit. It is the forced command of
# the GitHub Actions deploy key, so it only accepts "<environment> <sha>":
#
#   command="/usr/local/sbin/bcode-deploy",restrict ssh-ed25519 AAAA... bcode-gha-deploy
#
# The root-owned copy in /usr/local/sbin runs, not this file in the working tree,
# so a push cannot change what the key may do. Update it with:
#   install -m 755 -o root -g root /opt/b-code/deploy/bcode-deploy.sh /usr/local/sbin/bcode-deploy
set -euo pipefail

REPO_DIR=${REPO_DIR:-/opt/b-code}
LOCK_FILE=${LOCK_FILE:-/var/lock/bcode-deploy.lock}
HEALTH_CMD=${HEALTH_CMD:-"wget -qO- http://127.0.0.1:3002/api/health"}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}

die() { echo "bcode-deploy: $*" >&2; exit 1; }

# Arguments come from SSH (forced command) or the command line.
read -r -a ARGS <<< "${SSH_ORIGINAL_COMMAND:-$*}"
[ "${#ARGS[@]}" -eq 2 ] || die "usage: <environment> <sha>"
ENVIRONMENT=${ARGS[0]}
SHA=${ARGS[1]}

[ "$ENVIRONMENT" = "production" ] || die "unknown environment '$ENVIRONMENT' (only production)"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "sha must be 40 lowercase hex characters"

exec 9>"$LOCK_FILE"
flock -w 600 9 || die "another deploy is still running"

cd "$REPO_DIR"
git fetch --quiet --prune origin
git cat-file -e "${SHA}^{commit}" 2>/dev/null || die "commit $SHA is not on origin"

echo "bcode-deploy: $ENVIRONMENT -> $SHA (was $(git rev-parse HEAD))"
git checkout --quiet main
git reset --quiet --hard "$SHA"

docker compose --env-file .env.production -f docker-compose.prod.yml up -d --build app

echo "bcode-deploy: waiting for health"
deadline=$((SECONDS + HEALTH_TIMEOUT))
until eval "$HEALTH_CMD" >/dev/null 2>&1; do
  [ "$SECONDS" -lt "$deadline" ] || die "app not healthy after ${HEALTH_TIMEOUT}s"
  sleep 3
done
echo "bcode-deploy: healthy at $SHA"
