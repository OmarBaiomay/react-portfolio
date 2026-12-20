#!/usr/bin/env bash
# Real-Postgres test of restore_into in deploy/bcode-deploy.sh: ops shares B-Code's database and
# its tables have foreign keys into users/projects, which a plain pg_restore --clean cannot drop.
# Needs docker; starts and removes a throwaway postgres:16. Run: bash deploy/test/restore-pg.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
C=bcode-restore-test-$$
fails=0; passes=0
docker run -d --rm --name "$C" -e POSTGRES_PASSWORD=x --tmpfs /var/lib/postgresql/data postgres:16 >/dev/null || exit 1
trap 'docker rm -f "$C" >/dev/null 2>&1; rm -rf "$T"' EXIT
T=$(mktemp -d)
for _ in $(seq 1 60); do docker exec "$C" pg_isready -U postgres >/dev/null 2>&1 && break; sleep 1; done; sleep 1
q() { docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U postgres -d bcode -qtAc "$1"; }
check() { local name=$1; shift; if "$@"; then passes=$((passes+1)); else fails=$((fails+1)); echo "FAIL: $name"; fi; }
docker exec "$C" createdb -U postgres bcode

# B-Code tables, then ops tables pointing into them (as in bcode-ops migrations).
q "CREATE TABLE users (id int PRIMARY KEY, email text);
   CREATE TABLE projects (id int PRIMARY KEY, title text);
   CREATE TABLE _migrations (name text PRIMARY KEY);
   INSERT INTO users VALUES (1,'omar@x'); INSERT INTO projects VALUES (1,'B-Code'); INSERT INTO _migrations VALUES ('001');
   CREATE TABLE project_repos (id int PRIMARY KEY, project_id int REFERENCES projects(id) ON DELETE CASCADE);
   CREATE TABLE deploys (id int PRIMARY KEY, triggered_by int REFERENCES users(id) ON DELETE SET NULL);
   INSERT INTO project_repos VALUES (10,1); INSERT INTO deploys VALUES (20,1);"

BCODE_DEPLOY_LIB=1 source "$HERE/../bcode-deploy.sh"
set +e   # the script turns on errexit; this test checks exit codes itself
DOCKER=docker PG_USER=postgres PG_DB=bcode
docker exec "$C" pg_dump -U postgres -Fc $(excludes) bcode > "$T/before.dump"

# A new build's migration changes users and projects and adds data.
q "ALTER TABLE users ADD COLUMN phone text; INSERT INTO users VALUES (2,'new@x','1');
   ALTER TABLE projects ADD COLUMN slug text; INSERT INTO _migrations VALUES ('002');
   INSERT INTO deploys VALUES (21,2);"

restore_into "$C" "$T/before.dump"; code=$?
check "restore succeeds" [ "$code" -eq 0 ]
check "users schema is back" [ "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name='users' AND column_name='phone'")" = 0 ]
check "projects schema is back" [ "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name='projects' AND column_name='slug'")" = 0 ]
check "users rows are back" [ "$(q "SELECT string_agg(email, ',' ORDER BY id) FROM users")" = "omar@x" ]
check "migrations table is back" [ "$(q "SELECT string_agg(name, ',' ORDER BY name) FROM _migrations")" = "001" ]
check "ops rows are kept" [ "$(q "SELECT count(*) FROM deploys")" = 2 ]
check "ops foreign keys are back" [ "$(q "SELECT count(*) FROM pg_constraint WHERE contype='f' AND conrelid IN ('deploys'::regclass,'project_repos'::regclass)")" = 2 ]
q "INSERT INTO projects VALUES (5,'Tmp'); INSERT INTO project_repos VALUES (11,5); DELETE FROM projects WHERE id=5;"
check "cascade works after restore" [ "$(q "SELECT count(*) FROM project_repos WHERE id=11")" = 0 ]

# A broken dump changes nothing.
q "INSERT INTO users VALUES (3,'keep@x')"
head -c 300 "$T/before.dump" > "$T/broken.dump"
restore_into "$C" "$T/broken.dump" 2>/dev/null; code=$?
check "broken dump fails" [ "$code" -ne 0 ]
check "broken dump leaves the database alone" [ "$(q "SELECT count(*) FROM users")" = 2 ]

echo "pass=$passes fail=$fails"
[ "$fails" -eq 0 ]
