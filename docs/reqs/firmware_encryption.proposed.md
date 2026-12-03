# Encrypted Firmware Releases

**Status**: Proposed
**Created**: 2026-12-03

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
- Keys never go to git.

## Build-time injection

- `BUCKITUP_FW_KEYS` — comma-separated hex keys. `platform/config/target.exs` reads it
  into `config :chat, :firmware_keys_raw, "<string>"` (only firmware builds carry keys).
- `Chat.Firmware.Keys` parses it with `Application.compile_env/3`; an invalid entry
  (not 64 hex chars) raises at compile time → build fails with a clear message.
- All listed keys are compiled in → the device can decrypt releases made with any of them.
  Rotation: ship the new key alongside old ones, later encrypt with it.
- Empty / unset → no keys; device accepts only plain `.fw`.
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
  `{:ok, dst}` or `{:error, :bad_magic | :unsupported_version | {:unknown_key, id} | :corrupt | :truncated}`.
- `encrypted?(path)` — magic check.
- `parse_asset_name(name)` → `{:ok, %{version, key_id}}` | `:error`.
- Pure, keys passed in.

### 3. `Chat.Firmware.Keys` (chat) + platform config

- `all/0` (raw 32-byte keys), `ids/0`, `known?(key_id)`, `parse!/1` (used by
  compile_env and tests).
- `platform/config/target.exs` sets `:firmware_keys_raw` from `BUCKITUP_FW_KEYS`.

### 4. Build tooling (platform)

- `mix firmware.gen_key` — prints a new key and its id.
- `mix firmware.encrypt [--key-id ID] [--in path] [--out dir]` — encrypts
  `_build/.../platform.fw` with a key from `BUCKITUP_FW_KEYS` (**last** by default, or `--key-id`),
  writes `platform.<version>.<key_id>.fw.enc`.
- `mix firmware.decrypt <file.fw.enc>` — dev counterpart using keys from
  `BUCKITUP_FW_KEYS`.
- Makefile target `encrypted_image`: `image` + `mix firmware.encrypt`; removes stale
  `platform.*.fw.enc`.

### 5. Device decryption in upgrade path (platform)

- `Platform.Tools.Fwup.upgrade/1` (uploaded binary) and `upgrade_from_file/1` (GitHub
  download): if the source is `Chat.Firmware.Crypt.encrypted?/1` → decrypt with
  `Chat.Firmware.Keys.all/0` to `/data/platform.fw.dec`, run fwup on it, remove both files
  on success and failure. Plain `.fw` unchanged.
- Reasons (`:unknown_key`, `:corrupt`, …) surface to chat via
  `{:github_firmware_upgrade, {:error, reason}}` and the upload response.

### 6. Chat admin UI (chat)

- `GithubFirmwareUpgradeForm`: accepts `.fw` and `.fw.enc`; lists `.fw.enc` assets only
  when `Chat.Firmware.Keys.known?(key_id)`; prefers `.fw.enc` over `.fw` in the same
  release; shows key id.
- `FirmwareUpgradeForm`: `accept: ~w(.fw .enc)` (LiveView checks the last extension).
- Error texts for `unknown_key` / `corrupt`.

### 7. Decrypt tool for QA / non-technical users (platform)

- One self-contained file `platform/tools/fw-decrypt.html` (no build, no deps, works
  offline from disk — `file://` is a secure context, so WebCrypto is available).
- Drop a `.fw.enc`, paste a key → reads the header, checks key id matches the pasted key
  (`sha256` via WebCrypto), decrypts chunk by chunk with `crypto.subtle.decrypt`
  (`AES-GCM`, `iv` = blob nonce, `additionalData` = same AAD as above), offers
  `platform.<version>.fw` for download. Progress bar; clear errors (wrong key, corrupt,
  truncated, not a BKFW file).
- Reads via `File.slice`, so 100+ MB files don't load at once; output assembled as a
  `Blob` from decrypted parts.
- Nothing leaves the browser.
- Attached to each GitHub release as an asset next to the `.fw.enc`.
- Same test vectors as `Chat.Firmware.Crypt` (a fixture `.fw.enc` + key committed under
  `test/fixtures`), checked manually in Chrome and Firefox.

## Rollout

1. Release N: built with `BUCKITUP_FW_KEYS`, published as **plain** `.fw`. Ships keys +
   decryption.
2. Release N+1 onward: publish only `.fw.enc`, encrypted with the last key.

## Key rotation

- Keys are only ever **appended**; old keys stay forever (needed to decrypt old
  releases on burn and for QA).
- The release that introduces a new key must be encrypted with the previous key
  (`mix firmware.encrypt --key-id <previous>`), because devices in the field don't know
  the new one yet. From the next release on, the default (last key) is fine.
- Changing `BUCKITUP_FW_KEYS` requires recompiling chat (`compile_env`); platform's
  `prepare_chat` skips rebuilds when chat's git hash is unchanged, so a new key would be
  silently missing from the firmware. `prepare_chat` therefore adds the key
  ids (computed with `elixir -e`, same as `Keys.key_id/1`) to the `.chat_compiled` stamp —
  ids only, never keys.

## Testing

- EnigmaPq: AAD round-trip, wrong AAD fails, 2-arity output still decrypts.
- Crypt: round-trip for sizes 0, 1, chunk-1, chunk, chunk+1, multi-chunk; tampered
  header, tampered chunk, swapped chunks, truncated, appended garbage, unknown key id,
  wrong magic; key id known vector; asset name parsing.
- Keys: `parse!/1` valid / invalid / empty.
- Fwup: encrypted source decrypted then passed to fwup (Rewire); temp files removed on
  success and failure; plain source untouched.
- Chat forms: asset filter / preference / unknown key hidden.
