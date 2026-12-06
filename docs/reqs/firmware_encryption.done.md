# Encrypted Firmware Releases

**Status**: Done
**Created**: 2026-12-03
**Completed**: 2026-12-06

## Goal

Firmware published as GitHub release assets must not be readable by whoever downloads it.
Releases are encrypted on the build host with a random pre-shared key; the keys are
compiled into chat (part of the firmware), so the admin panel knows which releases the
device can decrypt, and the upgrade path decrypts before handing the file to `fwup`.

`fwup` (checked up to v1.17.2) cannot decrypt a `.fw` archive — its `cipher`/`secret`
options only encrypt partitions at write time (dm-crypt). Decryption is ours.

## Non-goals / threat model

- Protects against downloading releases from GitHub. Does **not** protect against someone
  holding a device or an SD card image: keys sit in the rootfs in plain form.
- No fwup signing (`fwup -S` / `-p`). Authenticity comes from AES-GCM: only key holders
  can produce a file that decrypts.
- Plain `.fw` stays accepted (first rollout, dev builds). Developers know which keys a
  build carries.

## Cipher

The chat's existing symmetric primitive: `EnigmaPq.aes_gcm_encrypt/2` /
`aes_gcm_decrypt/2` (AES-256-GCM, blob = `nonce(12) || ciphertext || tag(16)`,
`chat/lib/enigma_pq/enigma_pq.ex`). Extended with an AAD argument
(`aes_gcm_encrypt/3`, `aes_gcm_decrypt/3`; the 2-arity versions keep `<<>>` AAD and their
output unchanged).

## Keys

- A key is 32 random bytes, hex-encoded (64 chars). Generated with `mix firmware.gen_key`.
- **Key id** = first 6 hex chars of `sha256(raw_key_bytes)`, lowercase. Used in the file
  header and file name; never reveals the key.
- Key ids must be unique within the configured list (24-bit ids can collide):
  `Keys.validate!/0` and `mix firmware.encrypt` reject duplicates; `mix firmware.gen_key`
  regenerates until the id is new.
- Keys never go to git.

## Key configuration

Keys are read from `config :chat, :firmware_keys_raw` **at runtime**
(`Application.get_env`), not `compile_env`:

- **Firmware**: `platform/config/target.exs` sets it from `BUCKITUP_FW_KEYS` during
  `mix firmware`; the value lands in the release `sys.config`. Platform config is
  re-evaluated on every firmware build, so adding a key needs no chat recompile.
- **Server deploys**: `chat/config/runtime.exs` sets it from `BUCKITUP_FW_KEYS` at boot
  (only when the env var is set).
- `Chat.Firmware.Keys.validate!/0` runs in `Chat.Application.start/2`; an invalid entry
  (not 64 hex chars) stops the app with a clear message. `mix firmware.encrypt` and the
  `image`/`burn`/`zip` make targets validate the env before `mix firmware`.
- Empty / unset → no keys; only plain `.fw` accepted.
- Tests configure `:firmware_keys_raw` in `chat/config/test.exs`.

## File format (`.fw.enc`)

```
header (16 bytes):
  magic      "BKFW"          4 bytes
  version    0x01            1 byte
  key_id     3 bytes         (the 6 hex chars, as raw bytes)
  chunk_size uint32 BE       plaintext bytes per chunk (default 1 MiB)
  reserved   4 bytes zero

chunks, repeated:
  length     uint32 BE       blob length
  blob       EnigmaPq AES-GCM blob: nonce(12) || ciphertext || tag(16)
```

- AAD for each chunk = `header <> <<index::64, last::8>>`, `last` = 1 only for the final
  chunk. Prevents reordering, truncation and header tampering.
- Decryption fails if: magic mismatch, unknown version, unknown key id, any tag fails,
  data after the last chunk, or the stream ends without a `last` chunk.

## File naming

`platform.<version>.<key_id>.fw.enc` — e.g. `platform.0.9.42.3fa9c1.fw.enc`.
The header `key_id` is authoritative; the name lets the admin panel filter releases
without downloading.

## Components

### 1. AAD in `EnigmaPq` (chat)

`aes_gcm_encrypt/3`, `aes_gcm_decrypt/3` with AAD; 2-arity delegate with `<<>>`.

### 2. `Chat.Firmware.Crypt` (chat)

- `key_id(key)` → 6-char hex.
- `encrypt_file(src, dst, key, opts)` — streaming, chunked.
- `decrypt_file(src, dst, keys)` — streaming; picks key by header `key_id`; returns
  `{:ok, dst}` or `{:error, :bad_magic | :unsupported_version | {:unknown_key, id} | :corrupt | :truncated | {:write_failed, posix}}`;
  `dst` is removed on any error.
- `encrypted?(path)` — magic check.
- `parse_asset_name(name)` → `{:ok, %{version, key_id}}` | `:error`.
- Pure, keys passed in.

### 3. `Chat.Firmware.Keys` (chat) + platform config

- `all/0` (raw 32-byte keys, runtime `get_env`), `ids/0`, `known?(key_id)`, `parse!/1`,
  `key_id/1`, `validate!/0` (boot).
- `platform/config/target.exs` (firmware) and `chat/config/runtime.exs` (server) set
  `:firmware_keys_raw` from `BUCKITUP_FW_KEYS`.

### 4. Build tooling (platform)

- `mix firmware.gen_key` — prints a new key and its id.
- `mix firmware.encrypt [--key-id ID] [--in path] [--out dir]` — encrypts
  `_build/.../platform.fw` with a key from `BUCKITUP_FW_KEYS` (**last** by default, or `--key-id`),
  writes `platform.<version>.<key_id>.fw.enc`.
- `mix firmware.decrypt <file.fw.enc>` — dev counterpart using keys from
  `BUCKITUP_FW_KEYS`.
- No new make targets. `image`, `burn`, `zip` use `BUCKITUP_FW_KEYS`: set → artifact is
  `platform.$(version).<key_id>.fw.enc` (last key, or `FW_KEY_ID=<id>`); unset → plain
  `platform.$(version).fw` as today. Stale `platform.*.fw.enc` removed with the `.fw` ones.
  `FW_KEY_ID` without `BUCKITUP_FW_KEYS` fails the build (an encrypted release was meant).
- `zip` with keys set: the SD card image carries the keys in its `sys.config`, so the
  archive is encrypted with the same key (`mix firmware.encrypt --ext zip`) into
  `image.$(version).<key_id>.zip.enc` and the plain zip is removed; `mix firmware.decrypt`
  restores `image.$(version).zip`. Unset → plain `image.$(version).zip` as today.
- `upload` / `burn*` keep sending the plain `_build/.../platform.fw` over ssh.

### 5. Device decryption in upgrade path (platform)

- `Platform.Tools.Fwup.upgrade/1` (uploaded binary) and `upgrade_from_file/1` (GitHub
  download): if the source is `Chat.Firmware.Crypt.encrypted?/1` → decrypt with
  `Chat.Firmware.Keys.all/0` to `/tmp/platform.fw.dec`, run fwup on it, remove both files
  on success and failure. Plain `.fw` unchanged.
- Reasons (`:unknown_key`, `:corrupt`, …) surface to chat via
  `{:github_firmware_upgrade, {:error, reason}}` and the upload response.

### 6. Chat admin UI (chat)

- `GithubFirmwareUpgradeForm`: accepts `.fw` and `.fw.enc`; lists `.fw.enc` assets only
  when `Chat.Firmware.Keys.known?(key_id)`; prefers `.fw.enc` over `.fw` in the same
  release; shows key id.
- `FirmwareUpgradeForm`: `accept: ~w(.fw .enc)` (LiveView checks the last extension).
- Error texts for `unknown_key` / `corrupt`.

### 7. Download decrypted firmware from the admin panel (chat)

Keys are never handed out (no standalone decrypt tool). Whoever needs a plain `.fw`
(QA, burning a card) gets it from the admin panel:

- `GithubFirmwareUpgradeForm`: "Download decrypted" next to "Upgrade" for the selected
  release.
- `Chat.Firmware.Download` fetches the `.fw.enc`, decrypts it with `Chat.Firmware.Keys`,
  deletes the encrypted file and registers a single-use token (ETS, 10 min).
- `GET /admin/firmware/:token` (`ChatWeb.FirmwareDownloadController`) sends
  `platform.<version>.fw` as an attachment, then deletes file and token; otherwise 410.
  The unguessable single-use token is the authorization; tokens are created only from the
  admin LiveView.
- Encrypted download in `:firmware_download_dir` (platform: `/data`), decrypted file in
  `:firmware_tmp_dir` (platform: `/tmp`).
- One decrypt at a time; temp files removed on every failure and on expiry.
- Works on device and on server deploys alike.

## Plain firmware at rest

Decrypted firmware must never be left on persistent storage (power loss right after
decryption):

- Encrypted files may live in `/data`; decrypted files only in `/tmp`, which on the device
  is tmpfs (`size=377664k` ≈ 369 MB, ~10% of 3.7 GB RAM on RPi4; firmware ≈ 105 MB) and
  is wiped on power loss.
- Before decrypting, check tmp free space ≥ encrypted size + 20 MB (room for
  `/tmp/pg_run` etc.); otherwise fail with `:no_tmp_space`. If free space can't be read
  (`df` fails), skip the check: running out of space then surfaces as a write error while
  decrypting (`{:write_failed, :enospc}`, reported as `:no_tmp_space`), and the partial
  decrypted file is removed.
- Startup sweep (platform and chat) removes leftover firmware temp files — covers crashes
  without reboot and disk-backed tmp dirs on servers.
- Note: whoever holds the device already has the keys and the running firmware in plain
  form; this is hygiene, not a hard boundary.

## Rollout

1. Release N: built with `BUCKITUP_FW_KEYS`, published as **plain** `.fw`. Ships keys +
   decryption.
2. Release N+1 onward: publish only `.fw.enc`, encrypted with the last key.

## Key rotation

- Keys are only ever **appended**; old keys stay forever (needed to decrypt old
  releases on burn and for QA).
- The release that introduces a new key must be encrypted with the previous key
  (`FW_KEY_ID=<previous> make image`), because devices in the field don't know
  the new one yet. From the next release on, the default (last key) is fine.
- Changing `BUCKITUP_FW_KEYS` needs only a new `mix firmware` (runtime config) — no chat
  recompile.

## Implementation

Issues: Buckitup-chat/chat#967–#974 (label `spec:firmware-encryption`).

| Part | PR | Main modules |
|---|---|---|
| AAD in EnigmaPq | chat#976 | `EnigmaPq.aes_gcm_encrypt/3`, `aes_gcm_decrypt/3` |
| Keys | chat#975 | `Chat.Firmware.Keys`, `Chat.Firmware.KeyId` |
| Format | chat#978 | `Chat.Firmware.Crypt`, `Chat.Firmware.Crypt.Format` |
| Decrypt write errors | chat#988 | `Chat.Firmware.Crypt`; tmp space via `Chat.Db.Maintenance.path_available` |
| Build tooling | platform#126 | `Platform.Firmware.BuildKeys`, `mix firmware.gen_key/encrypt/decrypt` |
| Device decryption | platform#127 | `Platform.Firmware.Source`, `Platform.Tools.Fwup` |
| Server runtime keys | chat#979 | `chat/config/runtime.exs` |
| Admin UI | chat#980 | `GithubFirmwareUpgradeForm`, `GithubFirmwareReleases`, `FirmwareUpgradeForm`, `FirmwareError` |
| Decrypted download | chat#981 | `Chat.Firmware.Download`, `Chat.Firmware.DownloadTokens`, `ChatWeb.FirmwareDownloadController`, `GithubFirmwareDecryptedDownload` |

## Testing

- EnigmaPq: AAD round-trip, wrong AAD fails, 2-arity output still decrypts.
- Crypt: round-trip for sizes 0, 1, chunk-1, chunk, chunk+1, multi-chunk; tampered
  header, tampered chunk, swapped chunks, truncated, appended garbage, unknown key id,
  wrong magic; key id known vector; asset name parsing.
- Keys: `parse!/1` valid / invalid / empty.
- Fwup: encrypted source decrypted then passed to fwup (Rewire); temp files removed on
  success and failure; plain source untouched.
- Chat forms: asset filter / preference / unknown key hidden.
- Decrypted download: single use, expiry, cleanup, errors.
