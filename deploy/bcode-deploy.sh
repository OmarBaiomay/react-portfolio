#!/usr/bin/env bash
# Build and deploy B-Code on arena-vps to one exact commit. It is the forced command of
# the GitHub Actions deploy key, so it only accepts "<environment> <sha> [mode]":
#
#   production <sha> [restore_db]   /opt/b-code          -> bcodetech.com, app.bcodetech.com
#   staging    <sha> [fresh]        /opt/b-code-staging  -> stage.bcodetech.com, stage-app.bcodetech.com
#
#   command="/usr/local/sbin/bcode-deploy",restrict ssh-ed25519 AAAA... bcode-gha-deploy
#
# The root-owned copy in /usr/local/sbin runs, not this file in a working tree, so a push
# cannot change what the key may do. Update it with:
#   install -m 755 -o root -g root /opt/b-code/deploy/bcode-deploy.sh /usr/local/sbin/bcode-deploy
#
# Every build is an image tagged with its sha; the newest 6 per environment are kept, so an
# older build comes back without a rebuild. Before a production swap the database is dumped
# to $DUMP_DIR/<outgoing sha>.dump; if the new build never gets healthy, that dump and the
# previous image are put back. Going back to a build that lacks a migration the live one has
# needs "restore_db", which restores the dump taken when that build was last replaced.
# Staging runs on a copy of production data (first run, or "fresh"), without ops' tables
# and without AI keys.
#
# The work runs detached from the ssh session (its own session, log in $LOG_DIR), and the
# ssh side only follows the log: if GitHub's runner times out or the connection drops, the
# deploy still finishes, rollback included.
set -euo pipefail

PROD_DIR=${PROD_DIR:-/opt/b-code}
STAGING_DIR=${STAGING_DIR:-/opt/b-code-staging}
LOCK_FILE=${LOCK_FILE:-/var/lock/bcode-deploy.lock}
DUMP_DIR=${DUMP_DIR:-/root/backups/bcode-builds}
HEALTH_CMD_PRODUCTION=${HEALTH_CMD_PRODUCTION:-"wget -qO- http://127.0.0.1:3002/api/health"}
HEALTH_CMD_STAGING=${HEALTH_CMD_STAGING:-"wget -qO- http://127.0.0.1:3004/api/health"}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
KEEP=${KEEP:-6}
DOCKER=${DOCKER:-docker}
LOG_DIR=${LOG_DIR:-/var/log/bcode-deploy}
OPS_TABLES=(_ops_migrations project_repos repo_environments branch_deploy_settings pushes push_commits deploys ops_activity webhook_deliveries repo_stack)

die() { echo "bcode-deploy: $*" >&2; exit 1; }
say() { echo "bcode-deploy: $*"; }
excludes() { local t; for t in "${OPS_TABLES[@]}"; do printf -- '--exclude-table=%s ' "$t"; done; }

# restore_into <db container> <dump file>: puts the whole dump back in one transaction, or
# changes nothing and fails. Ops shares this database and its tables have foreign keys into
# users and projects, which pg_restore --clean cannot drop: they are set aside for the restore
# and put back NOT VALID (ops rows may name users the dump does not have).
restore_into() {
  local c=$1 dump=$2 sql ops code=0
  sql=$(mktemp)
  if ! "$DOCKER" exec -i "$c" pg_restore --clean --if-exists --no-owner -f - < "$dump" > "$sql"; then
    rm -f "$sql"; echo "bcode-deploy: $dump is not a readable dump" >&2; return 1
  fi
  ops=$(printf "'%s'," "${OPS_TABLES[@]}"); ops="ARRAY[${ops%,}]"
  {
    cat <<SQL
CREATE TEMP TABLE _ops_fk ON COMMIT DROP AS
  SELECT format('%I.%I', n.nspname, t.relname) AS tbl, c.conname, pg_get_constraintdef(c.oid) AS def
  FROM pg_constraint c
  JOIN pg_class t ON t.oid = c.conrelid JOIN pg_namespace n ON n.oid = t.relnamespace
  JOIN pg_class f ON f.oid = c.confrelid
  WHERE c.contype = 'f' AND t.relname = ANY($ops) AND NOT f.relname = ANY($ops);
DO \$\$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM _ops_fk LOOP EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.tbl, r.conname); END LOOP;
END \$\$;
SQL
    cat "$sql"
    cat <<'SQL'
SET search_path TO public;
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM _ops_fk LOOP
    EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s NOT VALID', r.tbl, r.conname, r.def);
  END LOOP;
END $$;
SQL
  } | "$DOCKER" exec -i "$c" psql -v ON_ERROR_STOP=1 --single-transaction -q -U "$PG_USER" -d "$PG_DB" >/dev/null || code=$?
  rm -f "$sql"
  return "$code"
}

# Tests source this file for its functions only.
if [ "${BCODE_DEPLOY_LIB:-}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

# ---------- arguments ----------
read -r -a ARGS <<< "${SSH_ORIGINAL_COMMAND:-$*}"
[ "${#ARGS[@]}" -eq 2 ] || [ "${#ARGS[@]}" -eq 3 ] || die "usage: <production|staging> <sha> [fresh|restore_db]"
ENVIRONMENT=${ARGS[0]}
SHA=${ARGS[1]}
MODE=${ARGS[2]:-keep}
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "sha must be 40 lowercase hex characters"

case "$ENVIRONMENT" in
  production)
    DIR=$PROD_DIR; COMPOSE=docker-compose.prod.yml; ENV_FILE=.env.production
    IMAGE=b-code-app; DB=bcode-pg-prod; HEALTH=$HEALTH_CMD_PRODUCTION
    [ "$MODE" = keep ] || [ "$MODE" = restore_db ] || die "production takes no '$MODE'" ;;
  staging)
    DIR=$STAGING_DIR; COMPOSE=deploy/docker-compose.staging.yml; ENV_FILE=.env.staging
    IMAGE=bcode-staging-app; DB=bcode-pg-staging; HEALTH=$HEALTH_CMD_STAGING
    [ "$MODE" = keep ] || [ "$MODE" = fresh ] || die "staging takes no '$MODE'" ;;
  *) die "unknown environment '$ENVIRONMENT' (production or staging)" ;;
esac

# ---------- detach from the ssh session ----------
if [ "${BCODE_DEPLOY_DETACHED:-}" != 1 ]; then
  mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
  LOG="$LOG_DIR/$(date +%Y%m%d-%H%M%S)-$ENVIRONMENT-${SHA:0:7}-$$.log"
  : > "$LOG"
  BCODE_DEPLOY_DETACHED=1 SSH_ORIGINAL_COMMAND="${ARGS[*]}" setsid -w bash "${BASH_SOURCE[0]}" >> "$LOG" 2>&1 < /dev/null &
  worker=$!
  tail -s 0.2 -n +1 -f --pid="$worker" "$LOG" 2>/dev/null || true
  code=0; wait "$worker" || code=$?
  ls -1t "$LOG_DIR"/*.log 2>/dev/null | tail -n +31 | xargs -r rm -f
  exit "$code"
fi

exec 9>"$LOCK_FILE"
flock -w 900 9 || die "another deploy is still running"

cd "$DIR"
git fetch --quiet --prune origin
git cat-file -e "${SHA}^{commit}" 2>/dev/null || die "commit $SHA is not on origin"

envval() { grep -E "^$2=" "$1" | tail -1 | cut -d= -f2- | tr -d "\"'"; }
PG_USER=$(envval "$ENV_FILE" POSTGRES_USER); PG_USER=${PG_USER:-postgres}
PG_DB=$(envval "$ENV_FILE" POSTGRES_DB); PG_DB=${PG_DB:-bcode}
compose() { APP_TAG=$1 "$DOCKER" compose --env-file "$ENV_FILE" -f "$COMPOSE" "${@:2}"; }
has_image() { "$DOCKER" image inspect "$IMAGE:$1" >/dev/null 2>&1; }
migrations() { git ls-tree --name-only "$1" server/src/db/migrations/ 2>/dev/null | sed 's#.*/##' | sort; }

LIVE=$(cat .live-sha 2>/dev/null || true)
[[ "$LIVE" =~ ^[0-9a-f]{40}$ ]] || LIVE=""
say "$ENVIRONMENT -> $SHA${MODE:+ ($MODE)}${LIVE:+, live $LIVE}"

# ---------- going back, with or without its database ----------
DUMP_TO_RESTORE=""
if [ "$MODE" = restore_db ]; then
  [ "$SHA" != "$LIVE" ] || die "$SHA is the live build: restore_db puts back an older build's database"
  DUMP_TO_RESTORE="$DUMP_DIR/$SHA.dump"
  [ -s "$DUMP_TO_RESTORE" ] || die "no database dump for $SHA, so it cannot be restored"
elif [ -n "$LIVE" ] && [ "$LIVE" != "$SHA" ]; then
  missing=$(comm -23 <(migrations "$LIVE") <(migrations "$SHA") | tr '\n' ' ')
  [ -z "${missing// /}" ] || die "$SHA lacks migrations the live build has: $missing; deploy it with restore_db to put its database back"
fi

# The build running before image tags existed is b-code-app:latest: give it the live sha's tag.
if [ -n "$LIVE" ] && ! has_image "$LIVE" && "$DOCKER" image inspect "$IMAGE:latest" >/dev/null 2>&1; then
  "$DOCKER" tag "$IMAGE:latest" "$IMAGE:$LIVE"
fi

# ---------- code and image ----------
if [ "$ENVIRONMENT" = production ]; then
  git checkout --quiet main
  git reset --quiet --hard "$SHA"
else
  git checkout --quiet --detach "$SHA"
fi
if has_image "$SHA"; then
  say "image $IMAGE:$SHA already built"
else
  say "building $IMAGE:$SHA"
  compose "$SHA" build app
fi

# ---------- data ----------
DUMPED=""
if [ "$ENVIRONMENT" = production ] && [ -n "$DUMP_TO_RESTORE" ]; then
  # Nothing may write while the database is replaced.
  compose "$SHA" stop app
fi
if [ "$ENVIRONMENT" = production ] && [ -n "$LIVE" ]; then
  mkdir -p "$DUMP_DIR"; chmod 700 "$DUMP_DIR"
  "$DOCKER" exec "$DB" pg_dump -U "$PG_USER" -Fc $(excludes) "$PG_DB" > "$DUMP_DIR/$LIVE.dump.tmp"
  mv "$DUMP_DIR/$LIVE.dump.tmp" "$DUMP_DIR/$LIVE.dump"
  DUMPED="$DUMP_DIR/$LIVE.dump"
  say "database saved to $DUMPED"
fi
if [ -n "$DUMP_TO_RESTORE" ]; then
  say "restoring the database of $SHA"
  if ! restore_into "$DB" "$DUMP_TO_RESTORE"; then
    [ -z "$LIVE" ] || compose "$LIVE" up -d --no-build app
    die "database restore failed; the database is unchanged and ${LIVE:-the previous build} is back up"
  fi
fi
if [ "$ENVIRONMENT" = staging ]; then
  compose "$SHA" up -d postgres
  for _ in $(seq 1 30); do "$DOCKER" exec "$DB" pg_isready -U "$PG_USER" -d "$PG_DB" >/dev/null 2>&1 && break; sleep 2; done
  has_data=$("$DOCKER" exec "$DB" psql -U "$PG_USER" -d "$PG_DB" -tAc "SELECT to_regclass('public._migrations') IS NOT NULL" 2>/dev/null || echo f)
  if [ "$MODE" = fresh ] || [ "$has_data" != t ]; then
    say "copying production data into staging"
    P_USER=$(envval "$PROD_DIR/.env.production" POSTGRES_USER); P_USER=${P_USER:-postgres}
    P_DB=$(envval "$PROD_DIR/.env.production" POSTGRES_DB); P_DB=${P_DB:-bcode}
    "$DOCKER" exec bcode-pg-prod pg_dump -U "$P_USER" -Fc $(excludes) "$P_DB" \
      | "$DOCKER" exec -i "$DB" pg_restore --clean --if-exists --no-owner -U "$PG_USER" -d "$PG_DB" || true
    "$DOCKER" exec "$DB" psql -U "$PG_USER" -d "$PG_DB" -c "DELETE FROM site_settings WHERE key = 'ai'" >/dev/null 2>&1 || true
  fi
fi

# ---------- swap and health ----------
compose "$SHA" up -d --no-build app
say "waiting for health"
deadline=$((SECONDS + HEALTH_TIMEOUT))
until eval "$HEALTH" >/dev/null 2>&1; do
  if [ "$SECONDS" -ge "$deadline" ]; then
    say "not healthy after ${HEALTH_TIMEOUT}s, rolling back"
    # Stop it first: it restarts and migrates on every start, which would undo the restore.
    compose "$SHA" stop app
    restore_failed=""
    if [ -n "$DUMPED" ] && ! restore_into "$DB" "$DUMPED"; then
      restore_failed=1
      say "DATABASE RESTORE FAILED: the database is as build $SHA left it"
    fi
    if [ -n "$LIVE" ] && has_image "$LIVE"; then
      if [ "$ENVIRONMENT" = production ]; then git reset --quiet --hard "$LIVE"; else git checkout --quiet --detach "$LIVE"; fi
      compose "$LIVE" up -d --no-build app
      say "back on $LIVE"
    fi
    die "build $SHA failed its health check${restore_failed:+; the database restore failed too}"
  fi
  sleep 3
done
echo "$SHA" > .live-sha
say "healthy at $SHA"

# ---------- keep the newest $KEEP images and dumps ----------
n=0
for tag in $("$DOCKER" images "$IMAGE" --format '{{.Tag}}'); do
  [ "$tag" = "$SHA" ] && continue
  n=$((n + 1))
  [ "$n" -lt "$KEEP" ] && continue
  "$DOCKER" rmi "$IMAGE:$tag" >/dev/null 2>&1 || true
done
if [ "$ENVIRONMENT" = production ] && [ -d "$DUMP_DIR" ]; then
  ls -1t "$DUMP_DIR"/*.dump 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f
fi
