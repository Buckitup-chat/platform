#!/bin/bash
# Builds a venue firmware for the buckitup_rpi4 system. Runs as an ordinary
# user (no sudo) on Linux or macOS, the Pi itself included.
#
#   venue/build-firmware.sh [nerves dir, default ~/nerves]
#
# Expects side by side in the nerves dir:
#   platform/  chat/  chat-frontend/  pg_query/   sources
#   secrets/   made by venue/prepare-secrets.sh
# Erlang/OTP 28.3 and Elixir 1.20 (the system's OTP), Node.js 22, fwup and
# squashfs-tools on PATH. Writes <nerves dir>/platform-venue.fw (mode 600: it
# carries the venue's settings, token and certificate key).
set -euo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8

root="${1:-$HOME/nerves}"
secrets="$root/secrets"
settings="$secrets/overlay/etc/venue/venue.env"
log="$root/build.log"

for d in platform chat chat-frontend pg_query; do
  [ -d "$root/$d" ] || { echo "missing $root/$d" >&2; exit 1; }
done
[ -f "$settings" ] && [ -s "$secrets/secret_key_base" ] || { echo "run venue/prepare-secrets.sh first" >&2; exit 1; }

domain="$(sed -n 's/^BUCKITUP_DOMAIN=["'\'']\{0,1\}\([^"'\'' #]*\).*/\1/p' "$settings" | tail -1)"
[ -n "$domain" ] || { echo "BUCKITUP_DOMAIN is not set in the venue settings" >&2; exit 1; }

step() { echo "== $* ($(date))" | tee -a "$log"; }
# Appends a command's output to the log with any secret_key_base value masked.
run() { "$@" 2>&1 | sed -u -E 's/(secret_key_base: ")[^"]*/\1<hidden>/g' >> "$log"; }
( umask 077; : > "$log" )

export MIX_TARGET=buckitup_rpi4 MIX_ENV=prod
export VENUE_SETTINGS="$settings" VENUE_OVERLAY="$secrets/overlay"
export SECRET_KEY_BASE="$(cat "$secrets/secret_key_base")"
[ -f "$HOME/.ssh/authorized_keys" ] && export NERVES_AUTHORIZED_KEYS="$HOME/.ssh/authorized_keys"

step "mix tooling"
run mix local.hex --force --if-missing
run mix local.rebar --force --if-missing
run mix archive.install hex nerves_bootstrap --force

step "web app for https://$domain/app/"
run bash -c "cd '$root/chat-frontend' && npm ci --legacy-peer-deps --no-audit --no-fund && DOMAIN='$domain' npm run build"
rm -rf "$root/chat/priv/static/app"
cp -r "$root/chat-frontend/dist" "$root/chat/priv/static/app"

step "chat's own static assets (old interface)"
# A host build of chat only for its digested static files. Chat checks that
# its key is the same at compile and run time, so it gets a throwaway one of
# its own, and its app is compiled afresh with it; the firmware's key is not
# involved.
run env MIX_TARGET=host SECRET_KEY_BASE="$(head -c 48 /dev/urandom | base64 | tr -d '\n')" \
  bash -c "cd '$root/chat' && rm -rf priv/db _build/prod/lib/chat && mix deps.get && mix compile && mix assets.setup && mix assets.deploy"

step "firmware"
run bash -c "cd '$root/platform' && mix deps.get && mix firmware"

fw="$root/platform/_build/${MIX_TARGET}_${MIX_ENV}/nerves/images/platform.fw"
install -m 600 "$fw" "$root/platform-venue.fw"
step "OK: $root/platform-venue.fw for $domain"
