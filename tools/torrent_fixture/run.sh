#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  metadata|transfer|all) mode=$1 ;;
  *) printf 'Usage: %s metadata|transfer|all\n' "$0" >&2; exit 2 ;;
esac

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
if [[ $(uname -s) != Linux || $(uname -m) != "$(docker version --format '{{.Server.Arch}}' | sed 's/^amd64$/x86_64/;s/^arm64$/aarch64/')" ]]; then
  printf 'Fixture requires a Linux Dart compiler matching the Docker architecture.\n' >&2
  exit 2
fi

# Docker Desktop can only bind paths shared with its VM. Stage the client
# beside the checked-out fixture, under the repository's ignored scratch tree.
mkdir -p -- "$root/.superpowers/torrent-fixture"
scratch=$(mktemp -d "$root/.superpowers/torrent-fixture/run.XXXXXXXX")
suffix=${scratch##*.}
network="pdm-torrent-fixture-$suffix"
image="pdm-torrent-fixture:$suffix"
seeder=''
network_id=''
image_built=0
cleanup() {
  local status=$?
  if [[ -n $seeder ]]; then
    if ((status != 0)); then docker logs "$seeder" 2>&1 || true; fi
    docker rm -f "$seeder" >/dev/null || true
  fi
  if [[ -n $network_id ]]; then docker network rm "$network_id" >/dev/null || true; fi
  if ((image_built)); then docker image rm "$image" >/dev/null || true; fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd -- "$root"
dart compile exe --packages=.dart_tool/package_config.json \
  apps/engine/test/torrent/metadata_probe.dart -o "$scratch/client"
chmod 755 "$scratch" "$scratch/client"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=swarm \
  -addext 'subjectAltName=DNS:swarm' -keyout "$scratch/fixture.key" \
  -out "$scratch/fixture.crt" >"$scratch/openssl.log" 2>&1
# Only the throwaway seeder needs the private key. Its process is unprivileged.
chmod 644 "$scratch/fixture.key" "$scratch/fixture.crt"
docker build -t "$image" tools/torrent_fixture
image_built=1
network_id=$(docker network create --internal "$network")
seeder=$(docker run --rm -d --network "$network_id" --network-alias swarm \
  --read-only --tmpfs /tmp:rw,nosuid,nodev --cap-drop ALL --security-opt no-new-privileges \
  --mount "type=bind,src=$root/tools/torrent_fixture/fixture.py,dst=/fixture.py,readonly" \
  --mount "type=bind,src=$scratch/fixture.key,dst=/fixture.key,readonly" \
  --mount "type=bind,src=$scratch/fixture.crt,dst=/fixture.crt,readonly" \
  "$image" python3 -I /fixture.py)
docker run --rm --network "$network_id" --read-only \
  --tmpfs /tmp:rw,nosuid,nodev --cap-drop ALL --security-opt no-new-privileges \
  --mount "type=bind,src=$scratch/client,dst=/client,readonly" \
  --mount "type=bind,src=$scratch/fixture.crt,dst=/fixture.crt,readonly" \
  "$image" /client "$mode"
