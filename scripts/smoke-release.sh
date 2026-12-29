#!/bin/sh
set -eu

artifact="${1:?usage: scripts/smoke-release.sh RELEASE_TARBALL}"
port="${CANOPY_SMOKE_PORT:-4568}"
root="${TMPDIR:-/tmp}/canopy-release-smoke-$$"
pid=""

cleanup() {
  if [ -n "$pid" ]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi

  rm -rf "$root"
}

trap cleanup EXIT
trap 'exit 1' INT TERM
mkdir -p "$root/home"
tar -xzf "$artifact" -C "$root"

export HOME="$root/home"
export DATABASE_PATH="$root/state/canopy.db"
export CANOPY_FILES_DIR="$root/state/files"
export SECRET_KEY_BASE="0123456789012345678901234567890123456789012345678901234567890123"
export PORT="$port"
export CANOPY_URL="http://127.0.0.1:$port"

unset PHX_SERVER
seed_output="$("$root/bin/canopy" eval 'Canopy.Release.seed()')"
case "$seed_output" in
  *"created agent @backend"*) ;;
  *) echo "initial seed did not create default agents" >&2; exit 1 ;;
esac

seed_output="$("$root/bin/canopy" eval 'Canopy.Release.seed()')"
case "$seed_output" in
  *"agent @backend already exists"*) ;;
  *) echo "second seed was not idempotent" >&2; exit 1 ;;
esac

export PHX_SERVER=true
"$root/bin/canopy" start > "$root/canopy.log" 2>&1 &
pid=$!

attempt=0
until response="$(curl --fail --silent "http://127.0.0.1:$port/health")"; do
  attempt=$((attempt + 1))

  if [ "$attempt" -ge 60 ]; then
    cat "$root/canopy.log" >&2
    exit 1
  fi

  sleep 1
done

case "$response" in
  *'"status":"ok"'*) ;;
  *) echo "unexpected health response: $response" >&2; exit 1 ;;
esac

test -f "$DATABASE_PATH"

# The release must not expose Erlang distribution: the only listener is the
# HTTP port on loopback, and no epmd is started from this release.
listeners="$(lsof -nP -a -p "$(lsof -nP -tiTCP:"$port" -sTCP:LISTEN)" -iTCP -sTCP:LISTEN -Fn | sed -n 's/^n//p' | sort -u)"
if [ "$listeners" != "127.0.0.1:$port" ]; then
  printf 'unexpected listeners:\n%s\n' "$listeners" >&2
  exit 1
fi

if pgrep -f "$root/erts-.*/bin/epmd" > /dev/null; then
  echo "release started epmd" >&2
  exit 1
fi

kill -TERM "$pid"
wait "$pid" || true
pid=""
printf '%s\n' "$response"
