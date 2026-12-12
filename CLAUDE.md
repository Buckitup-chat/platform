# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This is a Nerves-based embedded Elixir platform that runs on Raspberry Pi devices (rpi3, rpi3a, rpi4, bktp_rpi4). It manages USB storage devices, PostgreSQL databases, and integrates with a companion `chat` application via PubSub messaging.

## Build Commands

```bash
# Run tests
make test                           # or: MIX_TARGET=host MIX_ENV=test mix test
MIX_TARGET=host MIX_ENV=test mix test test/path/to/test.exs  # single test file
MIX_TARGET=host MIX_ENV=test mix test test/path/to/test.exs:42  # specific line

# Compile with warnings as errors
make check

# Build firmware for target device
export MIX_TARGET=bktp_rpi4         # or rpi3, rpi3a, rpi4
mix deps.get
mix firmware

# Upload firmware to device via network
mix upload

# Burn firmware to SD card
mix firmware.burn

# Full build + upload + ssh to device
make burn_in

# Generate coverage report
make cover
```

## Architecture

### Application Startup

`Platform.Application` starts different supervision trees based on target:
- **Host mode**: Runs emulated versions for local development/testing
- **Target mode**: Full hardware integration with networking, DNS, PostgreSQL, ZeroTier

### Key Supervision Hierarchies

**Platform.App.DeviceSupervisor**: Top-level supervisor for USB drive handling
- Manages `Platform.Drives` DynamicSupervisor
- Spawns `Platform.App.Drive.BootSupervisor` per detected USB drive

**Platform.App.DatabaseSupervisor**: Staged startup for the internal PostgreSQL instance (chat DB on device). Mirrors `BootSupervisor`'s pattern with compile-time host/target module selection.

**Platform.App.Drive.MainDbSupervisor / BackupDbSupervisor**: Per-drive supervisors for main and backup USB drives respectively. `MainDbSupervisor` runs the main drive as link plans (`Platform.Storage.MainPlan`: `:main_attach` on start, `:main_eject` on exit) via chat's `Chat.Storage.PlanRunner`. `BackupDbSupervisor` runs the backup drive as link plans (`Platform.Storage.BackupPlan`: `:backup_once` or `:backup_continuous`, following the Default and re-homing on `{:default_switched, _}`).

**CargoSyncSupervisor / OnlinersSyncSupervisor / UsbDriveDumpSupervisor**: not on links yet. Cargo and onliners copy scoped CubDB data with `Platform.Storage.Copier`; they, the dump and `BackupDbSupervisor` start through `Platform.Storage.Backup.Starter`.

**Platform.App.Drive.BootSupervisor**: Per-drive staged startup sequence
- Healer → Mounter → InternalDbAwaiter → Resolver → [PG init → daemon → DB creation → Repo → Migrations] → Decider
- `Platform.UsbDrives.Resolver` resolves the role first (`Chat.Storage.Role.from_mount/1`; blank drive → optional `optimize_fs` → role from `MediaSettings` → role dir; a taken role is ignored), then builds the rest of the tree: PG stages only for roles with `:pg`. Resolver also handles the dump override (`UsbDriveDumpRoom`). `Decider` maps the resolution to a scenario supervisor and starts it.
- Paths, PG port, run dir and repo come from `Chat.Storage.Unit` (PG at `<mount>/<role_dir>/pg`). The one-time `Platform.Storage.PqReset` moves the pre-unit PQ generation (`<mount>/pg`, `…/v.10.1_files/pq_files`) under the role dir in Resolve (removes what has no home); `DatabaseSupervisor` runs it for the internal unit before `InitPg`.
- Uses compile-time module selection: real modules on target, emulators on host

**Platform.Storage.BootWatchdog**: Monitors staged boot trees from outside. Fingerprints each tree every 30s; if a stage stalls (alive but wedged), kills the deepest stuck stage so supervisors can recover. Watches internal DB tree and each drive tree up to `Decider`.

### Staged Supervision Pattern

The `Platform` module provides helpers for building staged supervision trees:
- `{:stage, name, spec}`: Start stage supervisor, then child
- `{:step, name, spec}`: Start child, then stage supervisor
- `prepare_stages/2`: Builds nested supervision tree from spec list

### Device Identity

`Platform.DeviceId` reads the RPi hardware serial from `/proc/cpuinfo` to produce a stable device ID (e.g. `RPi4_<serial>`). Implements the `Chat.DeviceId` behaviour — on host/server the fallback `Chat.DeviceId.Default` uses HTTPS domain or MAC address. Device IDs anchor vouch token scopes (`device.<id>.*`).

### Inter-App Communication

`Platform.ChatBridge.Worker` communicates with the `chat` app via Phoenix PubSub:
- Listens on `chat->platform` topic
- Responds on `platform->chat` topic
- Handles: WiFi settings, LAN configuration, internet state (`Platform.Network.InternetMonitor` also pushes its changes), firmware upgrades, sensor connections

### Storage/Database Layer

- **USB drive detection**: `Platform.UsbDrives.Detector` watches for device insert/eject
- **PostgreSQL**: Per-drive instances with port = 5432 + (device letter - 'a' + 1)
- **Storage units**: a unit is one `(drive, role)` (`Chat.Storage.Unit`, `Role`, registry `Units`); the unit the system writes to is `Chat.Storage.Default`, switched only by `Default.switch_to/1`. Design: `../chat/docs/pq/reqs/files/pq_storage_units.done.md`
- **Replication**: chat's `Chat.Storage.Link` (bootstrap/replicate/stop across CubDB, PG, blobs); status in `Chat.Storage.Links`, read by `Platform.Storage.Logic.info/0`
- **Logical replication / diff-copy**: `Chat.Storage.Pg.LogicalReplicator` and `Chat.Storage.Pg.BatchSync` (live in chat)

### Target vs Host Modules

Compile-time switches in `BootSupervisor`:
| Target Module | Host Emulator |
|--------------|---------------|
| `Platform.Storage.Healer` | `Platform.Emulator.Drive.Healer` |
| `Platform.Storage.Mounter` | `Platform.Emulator.Drive.Mounter` |
| `Platform.Storage.Pg.*` (initdb, daemon, db creator) | `Platform.Emulator.EmptyBypass` |
| `Platform.Storage.Repo.Starter` | `Platform.Emulator.Drive.RepoStarter` |
| `Platform.Storage.Repo.MigrationRunner` | `Platform.Emulator.Drive.MigrationRunner` |
| `Platform.Storage.FsOptimizer` | `Platform.Emulator.Drive.FsOptimizer` |

On host each drive repo uses its own database (`<Chat.Repo database>_<device>`) on the local PG server, so drive scenarios run real sync and logical replication. In tests `Chat.Repo` uses `platform_test_chat` (created and migrated by the `mix test` alias); `DatabaseHelper.drop_drive_databases/0` drops drive DBs and their subscriptions/slots.

## Dependencies

External dependency at sibling directory:
- `../chat` - Chat application (required)
- `../pg_query` - PostgreSQL query parser (required)
- `../bktp_rpi4` - Custom Nerves system (for bktp_rpi4 target)

## Testing

Tests require PostgreSQL running locally. Test setup:
- Creates test databases via `Platform.Test.DatabaseHelper`
- Uses Ecto sandbox mode for isolation
- Test repos: `Platform.Test.InternalRepo`, `Platform.Test.MainRepo`

Integration tests are in files matching `*_integration_test.exs`.
