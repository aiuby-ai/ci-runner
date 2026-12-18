#!/usr/bin/env bash
# Installs or updates the AIUBY self-hosted runner on a Linux VM with Docker (amd64). As root:
#   curl -fsSLo aiuby-runner.sh https://raw.githubusercontent.com/aiuby-ai/ci-runner/main/install.sh
#   less aiuby-runner.sh
#   sudo bash aiuby-runner.sh node python      # job languages: node python go php java dotnet ruby (default: node)
# The runner key is asked for on the terminal and never goes through the command line. Run it again to update or to add
# languages; the saved key is kept. Extra settings (AIUBY_RUNNER_KINDS, AIUBY_DB_...) go in /etc/aiuby-runner/runner.env.
# Each image is pulled when available; otherwise it is built here, from this repository at the same version.
set -euo pipefail
RUNNER_VERSION=0.6.3
EXECUTOR_VERSION=0.22.1
CONF=/etc/aiuby-runner
WORK=/var/lib/aiuby-runner
NAME=aiuby-ci-runner
SOCK=/var/run/docker.sock
RUNNER_UID=10001

fail() { echo "error: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || fail "run as root (sudo)"
[ "$(uname -m)" = x86_64 ] || fail "only amd64 (x86_64) machines are supported"
command -v docker >/dev/null || fail "install Docker first: https://docs.docker.com/engine/install/"
command -v curl >/dev/null || fail "install curl first"
[ -S "$SOCK" ] || fail "Docker socket not found at $SOCK"
LANGS="${*:-node}"
for l in $LANGS; do
  case "$l" in node|python|go|php|java|dotnet|ruby) ;; *) fail "unknown language: $l" ;; esac
done
for p in "$CONF" "$CONF/key" "$CONF/runner.env" "$WORK"; do [ ! -L "$p" ] || fail "$p is a symbolic link"; done

SRC=""
cleanup() { [ -z "$SRC" ] || rm -rf "$SRC"; }
trap cleanup EXIT
source_tree() {
  [ -z "$SRC" ] || return 0
  SRC="$(mktemp -d)"
  echo "downloading source v$RUNNER_VERSION"
  curl -fsSL --proto '=https' "https://codeload.github.com/aiuby-ai/ci-runner/tar.gz/refs/tags/v$RUNNER_VERSION" \
    | tar -xz -C "$SRC" --strip-components=1 --no-same-owner
}
ready() { docker image inspect "$1" >/dev/null 2>&1 || docker pull -q "$1" >/dev/null 2>&1; }

RUNNER="ghcr.io/aiuby-ai/ci-runner:$RUNNER_VERSION"
if ! ready "$RUNNER"; then
  source_tree
  echo "building $RUNNER"
  docker build -q -t "$RUNNER" "$SRC/runner" >/dev/null
fi
for l in $LANGS; do
  image="ghcr.io/aiuby-ai/executor-ci-$l:$EXECUTOR_VERSION"
  if ready "$image"; then continue; fi
  source_tree
  echo "building $image (a few minutes)"
  bash "$SRC/executor/build.sh" "$EXECUTOR_VERSION" "$l" >/dev/null
  docker tag "aiuby-executor-ci-$l:$EXECUTOR_VERSION" "$image"
done

install -d -m 700 -o "$RUNNER_UID" -g "$RUNNER_UID" "$CONF" "$WORK"
if [ ! -s "$CONF/key" ]; then
  read -rsp "Runner key (shown once in AIUBY): " key </dev/tty
  echo
  [ -n "$key" ] || fail "empty key"
  ( umask 077; printf %s "$key" >"$CONF/key" )
  unset key
fi
[ -e "$CONF/runner.env" ] || ( umask 077; : >"$CONF/runner.env" )
chown "$RUNNER_UID:$RUNNER_UID" "$CONF/key"
chmod 400 "$CONF/key"

# A running job gets up to 10 minutes to finish before the old container is replaced.
if docker container inspect "$NAME" >/dev/null 2>&1; then
  docker stop -t 600 "$NAME" >/dev/null
  docker rm "$NAME" >/dev/null
fi
docker run -d --name "$NAME" --restart unless-stopped --read-only --tmpfs /tmp \
  --tmpfs "/home/runner:uid=$RUNNER_UID,gid=$RUNNER_UID" \
  --cap-drop ALL --security-opt no-new-privileges --group-add "$(stat -c %g "$SOCK")" --env-file "$CONF/runner.env" \
  -v "$SOCK:$SOCK" -v "$CONF/key:$CONF/key:ro" -v "$WORK:$WORK" "$RUNNER" >/dev/null
sleep 3
docker logs "$NAME" 2>&1 | tail -n 5
[ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$NAME")" = "true 0" ] || fail "the runner did not stay up; see: docker logs $NAME"
echo "done. Logs: docker logs -f $NAME"
