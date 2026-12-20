#!/usr/bin/env bash
# Tests for deploy/bcode-deploy.sh. Run: bash deploy/test/bcode-deploy.test.sh
# Throwaway git repos (an origin, a production clone, a staging clone) and a fake `docker`
# that logs every call. Images live in $T/images, one "name:tag" per line.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../bcode-deploy.sh"
fails=0; passes=0

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
commit() { git -C "$T/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "$1"; git -C "$T/origin" rev-parse HEAD; }
git init -q -b main "$T/origin"
mkdir -p "$T/origin/server/src/db/migrations"
touch "$T/origin/server/src/db/migrations/001_init.sql"; git -C "$T/origin" add -A
SHA1=$(commit one)
git clone -q "$T/origin" "$T/prod"; git clone -q "$T/origin" "$T/staging"
SHA2=$(commit two)
touch "$T/origin/server/src/db/migrations/002_more.sql"; git -C "$T/origin" add -A
SHA3=$(commit three)   # adds a migration
SHA4=$(commit four)    # same migrations as three
printf 'POSTGRES_USER=postgres\nPOSTGRES_DB=bcode\nPOSTGRES_PASSWORD=x\n' > "$T/prod/.env.production"
cp "$T/prod/.env.production" "$T/staging/.env.staging"
echo "$SHA1" > "$T/prod/.live-sha"
mkdir "$T/bin" "$T/dumps"

cat > "$T/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker APP_TAG=${APP_TAG:-} $*" >> "$DOCKER_LOG"
args="$*"
img=b-code-app; case "$args" in *staging*) img=bcode-staging-app ;; esac
case "$args" in
  "image inspect "*) grep -qx "$3" "$FAKE/images" ;;
  *" build app"*) echo "$img:$APP_TAG" >> "$FAKE/images" ;;
  "images "*) grep "^$2:" "$FAKE/images" | tac | sed 's/^[^:]*://' ;;
  "rmi "*) grep -vx "$2" "$FAKE/images" > "$FAKE/images.new"; mv "$FAKE/images.new" "$FAKE/images" ;;
  "tag "*) echo "$3" >> "$FAKE/images" ;;
  "exec "*pg_dump*) echo DUMPDATA ;;
  "exec "*to_regclass*) if [ -e "$FAKE/staging_empty" ]; then echo f; else echo t; fi ;;
  "exec -i "*psql*) cat >/dev/null; [ ! -e "$FAKE/psql_fails" ] || exit 3 ;;
  *) cat >/dev/null 2>&1 || true ;;
esac
FAKE
chmod +x "$T/bin/docker"

: > "$T/images"
run() { # run "<ssh original command>" [health-cmd]
  : > "$T/docker.log"
  out=$(SSH_ORIGINAL_COMMAND="$1" PATH="$T/bin:$PATH" DOCKER_LOG="$T/docker.log" FAKE="$T" \
        PROD_DIR="$T/prod" STAGING_DIR="$T/staging" LOCK_FILE="$T/lock" DUMP_DIR="$T/dumps" LOG_DIR="$T/logs" \
        HEALTH_CMD_PRODUCTION="${2:-true}" HEALTH_CMD_STAGING="${2:-true}" HEALTH_TIMEOUT=2 bash "$SCRIPT" 2>&1 </dev/null)
  code=$?
}
check() { local name=$1; shift
  if "$@"; then passes=$((passes+1)); else fails=$((fails+1)); echo "FAIL: $name"; echo "  exit=$code out=$out"; fi; }
no_docker() { [ ! -s "$T/docker.log" ]; }
logged() { grep -q -- "$1" "$T/docker.log"; }
not_logged() { ! grep -q -- "$1" "$T/docker.log"; }
first_line() { grep -n -- "$1" "$T/docker.log" | head -1 | cut -d: -f1; }
last_line() { grep -n -- "$1" "$T/docker.log" | tail -1 | cut -d: -f1; }

# ---------- argument checks (no docker at all) ----------
for bad in "production abc" "production ${SHA2^^}" "production ${SHA2}0" "production $SHA2; rm -rf /" "production" "" \
           "production $SHA2 extra" "staging $SHA2 restore_db" "production $SHA2 fresh" "dev $SHA2"; do
  run "$bad"
  check "refuses '$bad'" [ "$code" -ne 0 ]
  check "no docker for '$bad'" no_docker
done
run "production $(printf 'f%.0s' {1..40})"
check "refuses a sha origin does not have" [ "$code" -ne 0 ]
check "no docker for unknown sha" no_docker

# ---------- production ----------
echo "b-code-app:latest" >> "$T/images"
run "production $SHA2"
check "production deploys a pushed sha" [ "$code" -eq 0 ]
check "checks out the sha on main" [ "$(git -C "$T/prod" rev-parse HEAD)" = "$SHA2" ]
check "stays on main" [ "$(git -C "$T/prod" rev-parse --abbrev-ref HEAD)" = "main" ]
check "tags the running latest image as the live sha first" logged "tag b-code-app:latest b-code-app:$SHA1"
check "builds b-code-app:<sha> before compose up --no-build" [ "$(first_line " build app")" -lt "$(first_line "up -d --no-build app")" ]
check "uses the production compose file" logged "-f docker-compose.prod.yml"
check "production dumps DB before swap" [ "$(first_line "pg_dump")" -lt "$(first_line "up -d --no-build app")" ]
check "dump is named after the outgoing sha" [ -s "$T/dumps/$SHA1.dump" ]
check "dump leaves out ops tables" logged "--exclude-table=deploys"
check "records the live sha" [ "$(cat "$T/prod/.live-sha")" = "$SHA2" ]

run "production $SHA2"
check "existing image skips build" not_logged " build app"

run "production $SHA3"
check "missing image rebuilds" logged " build app"

run "production $SHA1"
check "migrations differ without restore_db is refused" [ "$code" -ne 0 ]
check "refusal names the missing migration" grep -q "002_more.sql" <<< "$out"
check "nothing swapped on refusal" not_logged "up -d"

run "production $SHA2 restore_db"
check "restore_db goes back with that build's dump" [ "$code" -eq 0 ]
check "restore_db restores the dump" logged "pg_restore"

run "production $SHA3"
check "equal migrations deploy without restore" [ "$code" -eq 0 ]
check "forward deploy needs no restore" not_logged "pg_restore"

run "production $SHA2 restore_db" false
check "fails when the app never gets healthy" [ "$code" -ne 0 ]
check "rollback restores dump then previous image" [ "$(last_line "pg_restore")" -lt "$(last_line "APP_TAG=$SHA3 .*up -d")" ]
check "live sha unchanged after rollback" [ "$(cat "$T/prod/.live-sha")" = "$SHA3" ]
check "rollback stops the failing app before restoring" [ "$(last_line "stop app")" -lt "$(last_line "pg_restore")" ]
check "restore_db stops the live app before restoring" [ "$(first_line "stop app")" -lt "$(first_line "pg_restore")" ]
check "rollback is loud about it" grep -q "back on $SHA3" <<< "$out"

for i in 1 2 3 4 5 6 7 8; do echo "b-code-app:old$i" >> "$T/images"; done
run "production $SHA3"
check "keeps 6 newest images" [ "$(grep -c '^b-code-app:' "$T/images")" -le 6 ]
check "never prunes the live image" grep -qx "b-code-app:$SHA3" "$T/images"
for i in 1 2 3 4 5 6 7 8; do echo x > "$T/dumps/old$i.dump"; done
run "production $SHA3"
check "keeps 6 newest dumps" [ "$(ls "$T/dumps" | wc -l)" -le 6 ]

# ---------- restore_db always restores ----------
run "production $SHA4"
check "forward to an equal-migration build" [ "$code" -eq 0 ]
run "production $SHA3 restore_db"
check "restore_db restores even when migrations are equal" logged "pg_restore"
check "restore_db with equal migrations succeeds" [ "$code" -eq 0 ]
run "production $SHA3 restore_db"
check "restore_db of the live build is refused" [ "$code" -ne 0 ]
check "nothing swapped when restoring the live build" not_logged "up -d"
run "production $SHA4"
touch "$T/psql_fails"
run "production $SHA3 restore_db"
rm "$T/psql_fails"
check "a failed restore fails the deploy" [ "$code" -ne 0 ]
check "a failed restore is reported" grep -qi "restore failed" <<< "$out"
check "no swap after a failed restore" not_logged "APP_TAG=$SHA3 .*up -d --no-build app"
check "the live build is back up after a failed restore" logged "APP_TAG=$SHA4 .*up -d --no-build app"

# ---------- staging ----------
touch "$T/staging_empty"
run "staging $SHA2"
check "staging deploys" [ "$code" -eq 0 ]
check "staging deploys into STAGING_DIR" [ "$(git -C "$T/staging" rev-parse HEAD)" = "$SHA2" ]
check "staging uses its compose file" logged "-f deploy/docker-compose.staging.yml"
check "staging builds bcode-staging-app" grep -qx "bcode-staging-app:$SHA2" "$T/images"
check "staging first run copies data" logged "pg_restore"
check "copy reads production" logged "exec bcode-pg-prod pg_dump"
check "copy leaves out ops tables" logged "--exclude-table=pushes"
check "copy deletes ai settings" logged "site_settings"
rm "$T/staging_empty"
run "staging $SHA2"
check "staging with data keeps it" not_logged "pg_restore"
run "staging $SHA2 fresh"
check "fresh copies prod data and deletes ai settings" bash -c "grep -q pg_restore '$T/docker.log' && grep -q site_settings '$T/docker.log'"

# ---------- lock ----------
: > "$T/order"
( SSH_ORIGINAL_COMMAND="staging $SHA2" PATH="$T/bin:$PATH" DOCKER_LOG="$T/d1" FAKE="$T" PROD_DIR="$T/prod" STAGING_DIR="$T/staging" \
  LOCK_FILE="$T/lock" DUMP_DIR="$T/dumps" LOG_DIR="$T/logs" HEALTH_CMD_STAGING="sleep 1" HEALTH_TIMEOUT=5 bash "$SCRIPT" >/dev/null 2>&1 </dev/null; echo first >> "$T/order" ) &
sleep 0.3
SSH_ORIGINAL_COMMAND="staging $SHA2" PATH="$T/bin:$PATH" DOCKER_LOG="$T/d2" FAKE="$T" PROD_DIR="$T/prod" STAGING_DIR="$T/staging" \
  LOCK_FILE="$T/lock" DUMP_DIR="$T/dumps" LOG_DIR="$T/logs" HEALTH_CMD_STAGING=true HEALTH_TIMEOUT=5 bash "$SCRIPT" >/dev/null 2>&1 </dev/null; code=$?; echo second >> "$T/order"
wait
check "second deploy waits for the lock" [ "$(head -1 "$T/order")" = "first" ]
check "second deploy still succeeds" [ "$code" -eq 0 ]

# ---------- the deploy outlives its ssh session ----------
git -C "$T/prod" checkout -q main
before=$(cat "$T/prod/.live-sha"); target=$SHA4; [ "$before" = "$SHA4" ] && target=$SHA3
( SSH_ORIGINAL_COMMAND="production $target" PATH="$T/bin:$PATH" DOCKER_LOG="$T/d3" FAKE="$T" PROD_DIR="$T/prod" STAGING_DIR="$T/staging" \
  LOCK_FILE="$T/lock" DUMP_DIR="$T/dumps" LOG_DIR="$T/logs" HEALTH_CMD_PRODUCTION="sleep 2" HEALTH_TIMEOUT=10 \
  exec bash "$SCRIPT" >/dev/null 2>&1 </dev/null ) &
wrapper=$!
sleep 0.5; kill -TERM "$wrapper" 2>/dev/null; wait "$wrapper" 2>/dev/null
for _ in $(seq 1 40); do [ "$(cat "$T/prod/.live-sha")" = "$target" ] && break; sleep 0.25; done
check "deploy finishes after its ssh session is killed" [ "$(cat "$T/prod/.live-sha")" = "$target" ]
check "the detached deploy keeps a log" bash -c "ls '$T/logs'/*.log >/dev/null 2>&1"

echo "pass=$passes fail=$fails"
[ "$fails" -eq 0 ]
