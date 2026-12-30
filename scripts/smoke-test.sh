#!/usr/bin/env bash
# Smoke test the plugin in a throwaway Homebridge before a release.
#
# Builds the npm package from the current commit and installs it into a test
# Homebridge container on the Docker host that runs your real Homebridge. The
# test container uses the same image and the same Homebridge version as the real
# one, its own data folder, and its own UI port. The script waits for the plugin
# to sign in to Abode and load its accessories, then asks you to check it in the
# Homebridge UI. If you say it works, the commit gets a "smoke-test" status on
# GitHub, which scripts/release.sh requires.
#
# Usage:
#   scripts/smoke-test.sh              build, deploy, check, record the result
#   scripts/smoke-test.sh --no-status  same, but record nothing on GitHub
#                                      (works with uncommitted or unpushed changes)
#   scripts/smoke-test.sh --down       stop the test container
#
# Settings come from .smoke-test.env in the repository root (git-ignored), or the
# environment. See scripts/smoke-test.env.example.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
[ -f .smoke-test.env ] && . ./.smoke-test.env

: "${SMOKE_HOST:?Set SMOKE_HOST (the ssh host that runs Homebridge) in .smoke-test.env}"
SMOKE_URL=${SMOKE_URL:-}
SMOKE_PROD_CONTAINER=${SMOKE_PROD_CONTAINER:-homebridge}
SMOKE_CONTAINER=${SMOKE_CONTAINER:-hb-smoke-test}
SMOKE_DIR=${SMOKE_DIR:-'~/homebridge-smoke-test'}
SMOKE_UI_PORT=${SMOKE_UI_PORT:-9999}
SMOKE_BRIDGE_PORT=${SMOKE_BRIDGE_PORT:-51827}
SMOKE_CHILD_PORT=${SMOKE_CHILD_PORT:-51828}
SMOKE_TIMEOUT=${SMOKE_TIMEOUT:-300}
SMOKE_SOAK=${SMOKE_SOAK:-30}
STATUS_CONTEXT=smoke-test

record_status=1
case "${1:-}" in
  --down)
    ssh "$SMOKE_HOST" "docker rm -f $SMOKE_CONTAINER >/dev/null 2>&1 && echo 'Stopped $SMOKE_CONTAINER.' || echo '$SMOKE_CONTAINER is not running.'"
    exit 0
    ;;
  --no-status) record_status=0 ;;
  '') ;;
  *) echo "Unknown option: $1" >&2; exit 2 ;;
esac

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mError: %s\033[0m\n' "$*" >&2; exit 1; }

SHA=$(git rev-parse HEAD)
SHORT=${SHA:0:7}
VERSION=$(jq -r .version package.json)

if [ "$record_status" = 1 ]; then
  [ -z "$(git status --porcelain)" ] || die "the working tree has changes. Commit them, or use --no-status."
  git fetch -q origin
  [ -n "$(git branch -r --contains "$SHA")" ] || die "$SHORT is not pushed to GitHub, so it can't get a status. Push it, or use --no-status."
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner)
fi

say "Building homebridge-abode-lights $VERSION from $SHORT"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
npm ci --no-audit --no-fund --loglevel=error
# npm ci rewrites the tracked yarn.lock; it isn't part of the package.
git checkout -q -- yarn.lock 2>/dev/null || true
npm run build --silent
npm pack --silent --pack-destination "$WORK" >/dev/null
TARBALL=$(ls "$WORK"/*.tgz)
[ -n "$(tar -tzf "$TARBALL" | grep '^package/dist/index.js$')" ] || die "the package has no dist/index.js"
DIST_HASH=$(shasum -a 256 dist/platform.js | cut -d' ' -f1)

say "Starting $SMOKE_CONTAINER on $SMOKE_HOST"
REMOTE_TGZ="/tmp/homebridge-abode-lights-$SHORT.tgz"
scp -q "$TARBALL" "$SMOKE_HOST:$REMOTE_TGZ"

# Everything below runs on the Docker host. Files in the test data folder are
# written from inside a container, as root, the way Homebridge writes them.
ssh "$SMOKE_HOST" bash -s -- \
  "$SMOKE_PROD_CONTAINER" "$SMOKE_CONTAINER" "$SMOKE_DIR" "$SMOKE_UI_PORT" \
  "$SMOKE_BRIDGE_PORT" "$SMOKE_CHILD_PORT" "$REMOTE_TGZ" "$SHORT" <<'REMOTE'
set -euo pipefail
PROD=$1 TEST=$2 DIR=${3/#\~/$HOME} UI_PORT=$4 BRIDGE_PORT=$5 CHILD_PORT=$6 TGZ=$7 SHORT=$8

IMAGE=$(docker inspect "$PROD" --format '{{.Config.Image}}')
PROD_DATA=$(docker inspect "$PROD" --format '{{range .Mounts}}{{if eq .Destination "/homebridge"}}{{.Source}}{{end}}{{end}}')
TZ_VALUE=$(docker inspect "$PROD" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^TZ=//p')
HB_VERSION=$(docker exec "$PROD" jq -r .version /homebridge/node_modules/homebridge/package.json)

for port in "$UI_PORT" "$BRIDGE_PORT" "$CHILD_PORT"; do
  if ss -ltn | awk '{print $4}' | grep -qE "[:.]$port\$" && ! docker inspect "$TEST" >/dev/null 2>&1; then
    echo "Port $port is already in use." >&2; exit 1
  fi
done

docker rm -f "$TEST" >/dev/null 2>&1 || true
mkdir -p "$DIR"

docker run --rm --entrypoint sh \
  -v "$DIR:/homebridge" -v "$PROD_DATA:/prod:ro" -v "$TGZ:/pkg.tgz:ro" \
  -e HB_VERSION="$HB_VERSION" -e SHORT="$SHORT" \
  -e UI_PORT="$UI_PORT" -e BRIDGE_PORT="$BRIDGE_PORT" -e CHILD_PORT="$CHILD_PORT" \
  "$IMAGE" -c '
set -e
cd /homebridge
mac() { od -An -N5 -tx1 /dev/urandom | awk "{printf \"0E:%s:%s:%s:%s:%s\", toupper(\$1), toupper(\$2), toupper(\$3), toupper(\$4), toupper(\$5)}"; }
pin() { od -An -N4 -tu4 /dev/urandom | awk "{printf \"%03d-%02d-%03d\", \$1 % 1000, (\$1 / 1000) % 100, (\$1 / 100000) % 1000}"; }

# The package of this commit, installed by the image on boot.
rm -f homebridge-abode-lights-*.tgz
cp /pkg.tgz "homebridge-abode-lights-$SHORT.tgz"
rm -rf node_modules/homebridge-abode-lights node_modules/.package-lock.json
jq -n --arg hb "$HB_VERSION" --arg pkg "file:homebridge-abode-lights-$SHORT.tgz" \
  "{dependencies: {homebridge: \$hb, \"homebridge-abode-lights\": \$pkg}}" > package.json

# First run: a config with its own bridge IDs and ports, and the Abode login and
# UI users copied from the real Homebridge on this host.
if [ ! -f config.json ]; then
  jq --arg bmac "$(mac)" --arg cmac "$(mac)" --arg pin "$(pin)" \
     --argjson ui "$UI_PORT" --argjson bport "$BRIDGE_PORT" --argjson cport "$CHILD_PORT" "
    {
      bridge: {name: \"Abode Smoke Test\", username: \$bmac, port: \$bport, pin: \$pin, advertiser: \"bonjour-hap\"},
      platforms: [
        {platform: \"config\", name: \"Config\", port: \$ui},
        ([.platforms[] | select(.platform == \"Abode Lights\")][0]
          | ._bridge = {username: \$cmac, port: \$cport})
      ]
    }" /prod/config.json > config.json
  chmod 600 config.json
  [ -f auth.json ] || { [ -f /prod/auth.json ] && cp /prod/auth.json auth.json; } || true
  echo "Created a test config. Bridge PIN: $(jq -r .bridge.pin config.json)"
fi
: > homebridge.log
'

docker run -d --name "$TEST" --network host --restart no \
  -e TZ="$TZ_VALUE" -e PGID=1000 -e PUID=1000 \
  -e HOMEBRIDGE_CONFIG_UI=1 -e HOMEBRIDGE_CONFIG_UI_PORT="$UI_PORT" \
  -v "$DIR:/homebridge" "$IMAGE" >/dev/null
rm -f "$TGZ"
echo "IMAGE=$IMAGE"
echo "HB_VERSION=$HB_VERSION"
REMOTE

INFO=$(ssh "$SMOKE_HOST" "docker inspect $SMOKE_CONTAINER --format '{{.Config.Image}}'; docker exec $SMOKE_PROD_CONTAINER jq -r .version /homebridge/node_modules/homebridge/package.json")
IMAGE=$(sed -n 1p <<<"$INFO")
HB_VERSION=$(sed -n 2p <<<"$INFO")

say "Waiting for the plugin (up to ${SMOKE_TIMEOUT}s; the first run installs Homebridge and takes longer)"
FAIL_RE='(homebridge-abode-lights|Abode Lights).*(Failed to|Error|error|process ended|exited)|Unhandled|uncaught|TypeError|ReferenceError|Cannot find module'
readlog() { ssh "$SMOKE_HOST" "docker exec $SMOKE_CONTAINER cat /homebridge/homebridge.log 2>/dev/null" | sed -E 's/\x1b\[[0-9;]*m//g'; }
fail() {
  printf '\n\033[31mSmoke test failed: %s\033[0m\n' "$1"
  [ -n "${2:-}" ] && printf '%s\n' "$2" | grep -aE "$FAIL_RE|abode|Abode" | tail -20
  echo "Full log: ssh $SMOKE_HOST docker exec $SMOKE_CONTAINER cat /homebridge/homebridge.log"
  exit 1
}

deadline=$((SECONDS + SMOKE_TIMEOUT))
ready=0
while [ $SECONDS -lt $deadline ]; do
  sleep 5
  ssh "$SMOKE_HOST" "docker inspect -f '{{.State.Running}}' $SMOKE_CONTAINER" 2>/dev/null | grep -q true || fail "the test container stopped"
  log=$(readlog)
  if grep -aqE "$FAIL_RE" <<<"$log"; then fail "errors in the log" "$log"; fi
  if grep -aq "Child bridge started successfully (plugin v$VERSION)" <<<"$log" &&
     grep -aq "Homebridge v$HB_VERSION .* is running on port $SMOKE_CHILD_PORT\." <<<"$log" &&
     grep -aqE 'Restoring existing accessory from cache:|Adding new accessory:' <<<"$log"; then
    ready=1; break
  fi
  printf '.'
done
[ "$ready" = 1 ] || fail "the plugin didn't load its accessories within ${SMOKE_TIMEOUT}s" "$(readlog)"

printf '\nPlugin is up. Watching the log for %ss more...\n' "$SMOKE_SOAK"
sleep "$SMOKE_SOAK"
log=$(readlog)
if grep -aqE "$FAIL_RE" <<<"$log"; then fail "errors in the log" "$log"; fi

INSTALLED_HASH=$(ssh "$SMOKE_HOST" "docker exec $SMOKE_CONTAINER sha256sum /homebridge/node_modules/homebridge-abode-lights/dist/platform.js" | cut -d' ' -f1)
[ "$INSTALLED_HASH" = "$DIST_HASH" ] || fail "the installed plugin isn't the one just built"

say "Automatic checks passed"
echo "  Commit:      $SHORT (plugin v$VERSION)"
echo "  Image:       $IMAGE"
echo "  Homebridge:  v$HB_VERSION"
echo "  Accessories:"
grep -aoE '(Restoring existing accessory from cache|Adding new accessory): .*' <<<"$log" | sed -E 's/^[^:]*: */    /' | sort -u
echo
echo "Check the plugin in the Homebridge UI${SMOKE_URL:+ at $SMOKE_URL}."
echo "Stop the test Homebridge afterwards with: scripts/smoke-test.sh --down"

if [ "$record_status" = 0 ]; then
  echo "(--no-status: nothing recorded on GitHub)"
  exit 0
fi

echo
read -r -p "Did the plugin work in the Homebridge UI? [y/N] " answer
if [[ "$answer" =~ ^[Yy] ]]; then
  state=success
else
  state=failure
fi
gh api "repos/$REPO/statuses/$SHA" -f state="$state" -f context="$STATUS_CONTEXT" \
  -f description="Homebridge v$HB_VERSION, $IMAGE" >/dev/null
echo "Recorded $STATUS_CONTEXT: $state on $SHORT."
[ "$state" = success ]
