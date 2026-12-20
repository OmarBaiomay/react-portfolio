#!/usr/bin/env bash
# Tests for deploy/bcode-deploy.sh. Run: bash deploy/test/bcode-deploy.test.sh
# Uses a throwaway git repo with an origin and a fake `docker` on PATH.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../bcode-deploy.sh"
fails=0; passes=0

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
git init -q -b main "$T/origin"
git -C "$T/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
SHA1=$(git -C "$T/origin" rev-parse HEAD)
git clone -q "$T/origin" "$T/app"
git -C "$T/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m two
SHA2=$(git -C "$T/origin" rev-parse HEAD)
touch "$T/app/.env.production"

mkdir "$T/bin"
cat > "$T/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >> "$DOCKER_LOG"
FAKE
chmod +x "$T/bin/docker"

run() { # run <ssh-original-command>; sets out, code
  : > "$T/docker.log"
  out=$(SSH_ORIGINAL_COMMAND="$1" PATH="$T/bin:$PATH" DOCKER_LOG="$T/docker.log" \
        REPO_DIR="$T/app" LOCK_FILE="$T/lock" HEALTH_CMD=true HEALTH_TIMEOUT=2 bash "$SCRIPT" 2>&1)
  code=$?
}
check() { # check <name> <condition...>
  local name=$1; shift
  if "$@"; then passes=$((passes+1)); else fails=$((fails+1)); echo "FAIL: $name"; echo "  exit=$code out=$out"; fi
}
no_docker() { [ ! -s "$T/docker.log" ]; }

run "production $SHA2"
check "deploys a pushed sha" [ "$code" -eq 0 ]
check "checks out the sha" [ "$(git -C "$T/app" rev-parse HEAD)" = "$SHA2" ]
check "stays on main" [ "$(git -C "$T/app" rev-parse --abbrev-ref HEAD)" = "main" ]
check "rebuilds the app service" grep -q "compose --env-file .env.production -f docker-compose.prod.yml up -d --build app" "$T/docker.log"

run "production $SHA1"
check "can roll back to an older sha" [ "$(git -C "$T/app" rev-parse HEAD)" = "$SHA1" ]

for bad in "production abc" "production ${SHA2^^}" "production ${SHA2}0" "production $SHA2; rm -rf /" "production" "" "production $SHA2 extra"; do
  run "$bad"
  check "refuses '$bad'" [ "$code" -ne 0 ]
  check "no docker for '$bad'" no_docker
done

run "staging $SHA2"
check "refuses environments it does not serve" [ "$code" -ne 0 ]
check "no docker for staging" no_docker

run "production $(printf 'f%.0s' {1..40})"
check "refuses a sha origin does not have" [ "$code" -ne 0 ]
check "no docker for unknown sha" no_docker

: > "$T/docker.log"
out=$(SSH_ORIGINAL_COMMAND="production $SHA2" PATH="$T/bin:$PATH" DOCKER_LOG="$T/docker.log" \
      REPO_DIR="$T/app" LOCK_FILE="$T/lock" HEALTH_CMD=false HEALTH_TIMEOUT=2 bash "$SCRIPT" 2>&1); code=$?
check "fails when the app never gets healthy" [ "$code" -ne 0 ]

echo "pass=$passes fail=$fails"
[ "$fails" -eq 0 ]
