#!/bin/bash
# Gathers what a venue build carries that must not be in git, from a device
# that already runs captive-mvp (Raspberry Pi OS): the venue settings, the DNS
# API token, the current certificate. Asks for the owner's
# password for /electric and keeps only its PBKDF2 hash. Makes the build's
# own SECRET_KEY_BASE once.
#
#   sudo venue/prepare-secrets.sh [secrets dir, default ~/nerves/secrets of the sudo user]
#
# Result, owned by the sudo user, mode 600/700:
#   <dir>/secret_key_base
#   <dir>/overlay/etc/venue/venue.env         settings + DEDYN_TOKEN
#   <dir>/overlay/etc/venue/admin_password    pbkdf2_sha256$...
#   <dir>/overlay/etc/venue/tls/{fullchain,key}.pem
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
owner="${SUDO_USER:?run with sudo from your own user}"
home="$(getent passwd "$owner" | cut -d: -f6)"
dir="${1:-$home/nerves/secrets}"
venue="$dir/overlay/etc/venue"

captive_env=/etc/captive/config.env      # config.env (captive-mvp setup.sh)
dns_env=/etc/buckitup/acme/dns.env       # DEDYN_TOKEN (captive-mvp buckitup/letsencrypt.sh)
tls=/etc/buckitup/tls

for f in "$captive_env" "$dns_env" "$tls/fullchain.pem" "$tls/key.pem"; do
  [ -f "$f" ] || { echo "missing $f: is captive-mvp with BuckitUp installed here?" >&2; exit 1; }
done

umask 077
install -d -m 700 -o "$owner" "$dir" "$dir/overlay" "$dir/overlay/etc" "$venue" "$venue/tls"

{ cat "$captive_env"; echo; grep -E '^[A-Z_]+=' "$dns_env"; } > "$venue/venue.env"
install -m 600 "$tls/fullchain.pem" "$venue/tls/fullchain.pem"
install -m 600 "$tls/key.pem" "$venue/tls/key.pem"

if [ ! -s "$dir/secret_key_base" ]; then
  head -c 48 /dev/urandom | base64 -w0 > "$dir/secret_key_base"
fi

echo "Password for the /electric table views (login: owner); typing is not shown."
python3 - "$venue/admin_password" <<'PY'
import base64, getpass, hashlib, os, sys
p1 = getpass.getpass("Password: ")
p2 = getpass.getpass("Again: ")
if not p1 or p1 != p2:
    sys.exit("passwords are empty or differ")
salt, n = os.urandom(16), 300000
h = hashlib.pbkdf2_hmac("sha256", p1.encode(), salt, n, 32)
with open(sys.argv[1], "w") as f:
    f.write("pbkdf2_sha256$%d$%s$%s\n" % (n, base64.b64encode(salt).decode(), base64.b64encode(h).decode()))
PY

chown -R "$owner:" "$dir"
echo "SECRETS-OK: $dir"
