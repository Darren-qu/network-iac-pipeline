# Shared helpers for the install scripts. Each script: sudo bash scripts/NN-name.sh   (from the kit folder)
# shellcheck shell=bash
set -euo pipefail
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$KIT/config.env" ] || { echo "config.env is missing: cp config.env.example config.env and fill it in"; exit 1; }
# shellcheck source=/dev/null
. "$KIT/config.env"

# shellcheck disable=SC2034  # GITEA_URL is used by the scripts that source this file
if [ -n "${GITEA_TLS_CERT:-}" ]; then GITEA_URL="https://$GITEA_HOST:$GITEA_HTTP_PORT"; else GITEA_URL="http://$GITEA_HOST:$GITEA_HTTP_PORT"; fi

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok: %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run with sudo"; }
need_ubuntu() {
  # shellcheck source=/dev/null
  . /etc/os-release
  [ "$ID" = ubuntu ] && [ "${VERSION_ID%%.*}" -ge 24 ] || die "these scripts are tested on Ubuntu 24.04"
}
gen() { openssl rand -hex "${1:-24}"; }   # random secret, hex; never printed by the scripts

# ask_secret VAR "prompt": read twice, not echoed, not empty.
ask_secret() {
  local a b
  while :; do
    read -rsp "$2: " a; echo
    read -rsp "   again: " b; echo
    [ -n "$a" ] && [ "$a" = "$b" ] && break
    echo "   empty or not the same - try again"
  done
  printf -v "$1" '%s' "$a"
}

# confirm "question": y/N
confirm() { local r; read -rp "$1 [y/N] " r; [ "$r" = y ] || [ "$r" = Y ]; }

# fetch_checked URL SHA256_URL DEST: download and refuse a file whose checksum does not match the published one.
fetch_checked() {
  local want
  curl -fsSL "$1" -o "$3"
  want=$(curl -fsSL "$2" | awk '{print $1}')
  [ -n "$want" ] || die "no checksum at $2"
  echo "$want  $3" | sha256sum -c --quiet || die "checksum mismatch for $1"
}

install_packages() {
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
}

install_docker() {
  command -v docker >/dev/null || install_packages docker.io docker-compose-v2
  systemctl enable --now docker >/dev/null
}

# wait_http URL [seconds]: until the URL answers 200/302
wait_http() {
  local _
  for _ in $(seq 1 "${2:-300}"); do
    case $(curl -ks -o /dev/null -w '%{http_code}' "$1" || true) in 200|302) return 0 ;; esac
    sleep 1
  done
  die "$1 did not answer within ${2:-300}s"
}
