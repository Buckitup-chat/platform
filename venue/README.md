# Venue firmware

A venue build turns the device into a venue's guest Wi-Fi with BuckitUp on the
venue's own domain, the same service captive-mvp sets up on Raspberry Pi OS:

- **Portal** on port 80 (`Platform.Venue.Portal`): a "Connect" page that opens
  the phone's internet (`Platform.Venue.Gate`, iptables), then the link to
  BuckitUp. It answers only on the access point's address.
- **HTTPS on 443** (`Platform.Venue.FrontDoor`): passes the chat endpoint only
  the web app, its sync and relay paths, and the old LiveView interface
  (`/trusted`, the device admin). The `/electric` table views ask for the
  owner's password (login `owner`). Everything else of the endpoint answers 404.
  The endpoint itself listens on loopback.
- **Certificate** from Let's Encrypt over DNS-01 (`Platform.Venue.Acme`),
  renewed 30 days before expiry. The domain's `_acme-challenge` is a CNAME to
  `_acme-challenge.<BUCKITUP_ACME_ALIAS>`, a zone delegated to deSEC; the
  device writes the TXT record there with `DEDYN_TOKEN`.

Without `VENUE_SETTINGS` at build time none of this is compiled in.

## What the firmware carries

Settings, token, the starting certificate and the password hash go into the
firmware image (`VENUE_OVERLAY` → `/etc/venue/`), so the image is the venue's
own: build it on the venue's device, keep it there (mode 600), do not publish
it. The repository holds none of them.

| File in the image | Content |
|---|---|
| `/etc/venue/venue.env` | captive-mvp's config.env keys: `SSID`, `WIFI_PASSWORD` (empty: open network), `COUNTRY`, `AP_ADDRESS` (default 192.168.50.1), `BUCKITUP_DOMAIN`, `BUCKITUP_ACME_ALIAS`, `VENUE_NAME`, `TEXT_*`, `OPEN_MINUTES`, plus `DEDYN_TOKEN` |
| `/etc/venue/admin_password` | `pbkdf2_sha256$<iterations>$<salt>$<hash>` of the /electric password |
| `/etc/venue/tls/` | the certificate to start with; renewals go to `/root/venue/tls` |

The build also sets `SECRET_KEY_BASE` (made once per venue) and adds the build
host's `~/.ssh/authorized_keys` to the device's SSH keys.

`ACME_DIRECTORY` in venue.env points the client elsewhere, e.g. at Let's
Encrypt staging for a test.

## Build on the Pi that runs captive-mvp

Layout: `~/nerves/{platform,chat,chat-frontend,pg_query}`; `pg_query` is
`electric-sql/pg_query_ex` at the version chat locks, with submodules.
Tools: Erlang/OTP 28.3 and Elixir 1.20 (the buckitup_rpi4 system's OTP),
Node.js 22, `fwup`, `squashfs-tools`, `libmnl-dev`.

```bash
sudo ~/nerves/platform/venue/prepare-secrets.sh   # copies settings, token, certificate; asks the /electric password
~/nerves/platform/venue/build-firmware.sh          # → ~/nerves/platform-venue.fw
sudo ~/nerves/platform/venue/burn-sd.sh            # → the card in the Pi's own microSD slot
```

The Pi boots USB before the card (BOOT_ORDER 0xf14): to start the venue
firmware, power off and disconnect the USB SSD. Keep the SSD disconnected
while the firmware runs: the platform treats USB drives as its storage.
