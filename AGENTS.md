# AGENTS.md: Hangar

Lightweight QEMU VM manager with web UI and optional native WebView wrapper.
Zig 0.17.1. No libvirt.

Original code is GPL-3.0-or-later (`LICENSE`, `README.md`); dependency notices stay
separate. Private reports use `SECURITY.md`. Append change evidence to `PROVENANCE.md`.

## Safety

- Fix failing code, never weaken gates, assertions, or rules to pass.
- Daemon runs share `/tmp/hangar-daemon.sock` and unlink it at startup. A different
  `KV_PORT` or temporary HOME does not isolate that socket. Run daemon-backed tests
  only in an isolated filesystem namespace or after confirming no other daemon
  owns the socket. Never delete another session's socket or kill its processes.
- Test daemons need temporary `HOME` and `HANGAR_CONFIG_HOME` plus
  `KV_API_KEY=hangar`; inherited settings can expose the listener or load real VMs.
  Never commit a real API key.

## Build / Run / Test Commands

```bash
zig build check        # Build + fmt + shell/YAML lint + unit/fuzz suite + test-cli
zig build web          # Build + launch web backend (HTTP on :9080; also the remote daemon)
zig build webui        # Build + launch native WebView desktop wrapper
zig build test         # Unit + fuzz tests; local sockets and optional QEMU subprocesses
zig build web-e2e      # Web UI end-to-end tests (Playwright; needs bun install + chromium)
zig build test-api     # HTTP API integration test (spawns a real daemon)
zig build test-vmrun   # vmrun CLI integration test (spawns a real daemon)
```

`test-cli` covers help/version and stdout-failure exit codes for all three
binaries, plus invalid client API-key checks without a daemon.
CI runs the build, lint and unit/fuzz steps; `test-cli` is an additional local check.
Integration and browser tests remain standalone.

Static analysis (blocking CI steps, all scoped to git-tracked files so vendored
code and scratch trees are excluded):

```bash
zig build fmt-check    # zig fmt --check --ast-check over tracked *.zig/*.zon
zig build lint-shell   # shellcheck over tracked *.sh
zig build lint-yaml    # yamllint over tracked *.yml/*.yaml (CI workflows)
bun run lint           # oxlint strict + Rika anti-slop + @shadcn/lint over src/web/ui, scripts and tests
bun run typecheck      # tsc --noEmit over src/web/ui, scripts and tests
bun run test           # bun test over src/web/ui (pure logic: formatting, inventory, settings, decoders)
bun run build:web      # bundle src/web/ui to src/web/dist (zig build runs this itself)
```

`build.zig` owns lint flags; `.yamllint` owns the YAML rule set;
`.github/workflows/ci.yml` owns CI setup. Preserve file-enumeration failure
propagation and whitespace-safe filenames. `fmt-check` uses the Zig executable
running the build. `lint-shell` uses `--norc` so machine-local ShellCheck
configuration cannot change the blocking rule set. `lint-yaml` passes `-c` for
the same reason and runs `yamllint --no-warnings`, so every rule in `.yamllint`
blocks. Both tools are installed in CI from apt: a version the checked-in
configs do not parse must fail loudly, not pass quietly.
Run `bun install --frozen-lockfile` before builds that bundle the web UI.
CI installs system build dependencies from the Ubuntu runner's signed Ubuntu
sources. The workflow excludes unrelated vendor package feeds on the runner.

### Running a single test module

Each test module registered in `build.zig` has a `test-unit-<module>` step,
which reuses the full suite's linker flags, libraries, and module imports.
`-Dtest-filter=<substring>` narrows `test` and every `test-unit-<module>` step to
the matching test names:

```bash
zig build test-unit-persist
zig build test-unit-qmp
zig build test-unit-vnc_client
zig build test -Dtest-filter="secondary NIC modes"
```

Imported tests run too. `test-unit-vmrun` is the unit module; `test-vmrun` remains
the standalone daemon integration suite. `zig build --help` lists all steps.

## Critical Constraints

### No `std.json`
`std.json` pulls in f128 float math that causes linker errors with the system `cc` link step. All JSON is hand-rolled in `persist.zig` (also `qmp.zig`, `vnet.zig`). Never import or use `std.json`.

### Build link step
Tests and the three shipped executables must use `use_llvm = true, use_lld = true`.
The shipped executables also enable PIE.

### `std.Io`
Filesystem, process, networking, and threading go through `std.Io`. Never use the removed/emptied APIs:

- FS: `std.Io.Dir.cwd().<op>(appio.io(), ...)`, never `std.fs.cwd()`.
- Unix sockets: `usock.UnixStream` (libc-backed), `std.net` is gone.
- Mutex: `sync.SpinMutex`, `std.Thread.Mutex` is gone.
- Env / sleep / clock: `appio.getenv`, `appio.sleepMs`, `std.c.clock_gettime`.
- Process spawn for QEMU: `qemu.forkExec` / `qemu.runWait` (manual `fork` + `execvp`). These preserve the real environment (`DISPLAY`, `HOME`, `XDG_RUNTIME_DIR`, ...). Never `std.process.spawn`.

### C bindings
Use the pinned Zig translate-c package from the build graph for libvncclient.
No module links GLib/gio. The SPICE path is a raw TCP relay in `wsproxy.zig`
with the vendored browser client.

## State & Wiring

- There is no `App` struct. All shared state lives as module-level globals in `appstate.zig`:
  - `vms` / `vm_count` / `vms_mutex`, `prefs`, `g_vmm` + `g_vmm_handles`, undo state.
- `web_server.zig` is both the local web UI server and the remote daemon. Remote clients (`vmrun`, `webui_app`) talk to it via `transport.zig` (Unix/TCP + HTTP helpers).
- `web_server.zig` is the router + VM CRUD/lifecycle core; cohesive handler groups and leaf utilities have been carved into their own modules, which `web_server` `@import`s and (for the leaf helpers) aliases so call sites read unchanged:
  - HTTP plumbing (leaf): `httpreq.zig` (request-line/header/route parsers + `formField` for one `key=value` of a form body), `httpresp.zig` (status codes + response writer + `isServerErrToken`/`sanitizeHeaderValue`), `wlog.zig` (structured logging), `netutil.zig` (socket constants + `setTcpNoDelay`), `auth.zig` (API-key check, exempt list, host/WS gates).
  - Handler groups: `snapshots.zig`, `migrate.zig`, `disk.zig` (info/compact/resize), `cdrom.zig`, `guestagent.zig`, `streams.zig` (conn-streaming: screenshot/download/upload/exportOva), `wsproxy.zig` (VNC/SPICE/serial relays), `framebuffer.zig`, `vmrender.zig` (list + detail renders). `catalog.zig` is model/persistence, not a handler group.
  - Uniform `POST /api/vms/<id>/<action>` routes and create/save form fields are
    table-driven, not copy-pasted arms; the table names and extension rule are in
    `src/AGENTS.md`.
- Hypervisor abstraction: the `g_vmm.*Fn` dispatch table (`hv/interface.zig` + `hv/qemu_backend.zig`) covers PROCESS lifecycle only. Guest control (pause/resume/shutdown/reset/cdrom/migrate/screenshot) goes directly to QMP via `web_server.vmQmpByName` (fresh connection, lock released); offline disk/snapshot ops call `qemu.*`/`qemu-img` directly. See `src/hv/AGENTS.md` before widening the interface.

## Configuration (environment variables)

`web_server.main` validates `KV_API_KEY` and `KV_PORT` before reading VM state or
autostarting guests. All variables are optional.

| Variable | Default | Effect |
| --- | --- | --- |
| `KV_API_KEY` | `hangar` (built-in) | X-API-Key secret. **Setting it also opts the daemon into binding all interfaces (`::`).** With no key set, the daemon binds **loopback only** (`::ffff:127.0.0.1`, the IPv4-mapped loopback on its dual-stack socket) so the weak default is never reachable off-host. Must be 1–64 printable-ASCII bytes (no spaces or control characters); an invalid value aborts startup. Setting it to the built-in default value (`hangar`) is treated as unset, the daemon stays loopback-only rather than exposing all interfaces behind the known default. |
| `KV_PORT` | `9080` | TCP listen port. Must parse as a non-zero `u16`; otherwise startup aborts. |
| `HANGAR_CONFIG_HOME` | `$HOME` | Home directory that holds `.config/hangar/` state (see Persistence). |

For any non-local deployment, set a strong `KV_API_KEY` (which is also what exposes the daemon beyond loopback).

## Persistence

- VMs: `~/.config/hangar/vms.json` (override via `HANGAR_CONFIG_HOME`).
- Virtual networks: `~/.config/hangar/networks.json` (owned by `vnet.zig`).
- Only configuration is persisted. Runtime state (`status`, `pid`, ...) is never written.
- Adding a `VmConfig` field has a fixed checklist in `src/AGENTS.md`; follow it there.

## Testing

- Tests live at the bottom of each module's `.zig` (not in separate files), except for thin wrappers (`appstate_test.zig`, `hv_*_test.zig`).
- Fuzz tests are deterministic PRNG harnesses (fixed seed) and are ordinary `zig build test` entries. They cover parsers, setters, arg builders, and pure helpers. Enum and `qemu.zig` arg-builder test rules live in `src/AGENTS.md`.
- **Confirm source or embedded-asset changes with `zig build` (the exe link), not only a single-module test:** tests may not instantiate code reachable solely through the executable. A missing string in a binary does not prove cache corruption. Check the worktree, build options, and artifact path first; if needed, rebuild with fresh repository-local `--cache-dir` and `--prefix` paths rather than deleting existing caches or outputs.
- The Playwright e2e suite and the shell integration tests are **standalone** steps, not part of `zig build test`; they spawn real daemons. **Every user-facing workflow must ship an e2e test with the feature, never after.** Setup commands, per-suite isolation, and result-reading rules are in `tests/AGENTS.md`.

## Code Style & Conventions

- `//!` module doc at the top of every `.zig`; `///` docs on public functions (1-3 lines).
- Imports: `std` first, then local files as string literals (`@import("vm.zig")`).
- Enums follow the exact `vm.zig` pattern (see `DiskFormat`, `GuestOs`, etc.):
  - `count`, `toIndex`, `fromIndex` (safe default), `toStr` (QEMU CLI value), `label` (UI).
- Naming: `PascalCase` types, `camelCase` functions, `SCREAMING_SNAKE` hard limits, `snake_case` for enum variants and source lists.
- Fixed-size buffers for VM data (`name_buf`, `disk_path_buf`); C interop uses `[*:0]const u8`; internal slices are `[]const u8`, converted with `std.mem.span()` only at interop boundaries.
- UI terminology follows VMware Workstation conventions:
  - "Power On" / "Power Off", "Suspend" / "Resume", "Shut Down Guest", "Take Snapshot" / "Revert to Snapshot", "VM Library", "Settings".
- Config enums are stored in JSON as their `toStr` values (e.g. `"qcow2"`, `"gtk"`, `"user"`).

## Zig Idioms & Rules

Target **Zig 0.17.1**. Never write code that assumes older `std.fs`, `std.net`, `std.posix`, or `std.Thread` APIs. See the `std.Io` migration constraint above for the required replacements.

### Builtins & comptime
- Prefer builtins/comptime over hand-rolled bit or type work: `@typeInfo`, `@intCast`, `@fromBackingInt`, `@splat`, `@memcpy`, `@atomicLoad`/`@atomicStore`.
- There is **no** `@builtin`. Platform/build info comes from `const builtin = @import("builtin");`.

### Avoid low-level OS work
- No direct syscalls; no new `fork`/`exec` code.
- Avoid `std.os`, `std.posix`, and raw libc unless there is no suitable standard-library API.
- Keep existing low-level code behind the local wrappers (`usock`, `appio`, `qemu`).
- Process spawning: use `std.process` only where its environment handling is safe. Keep QEMU/`qemu-img` on the existing `qemu.forkExec`/`runWait` wrapper until the env-stripping issue is proven fixed with tests.

### Ownership
- Functions that allocate must document who frees.
- Prefer caller-provided buffers for hot paths and config serialization; reach
  for an allocator only when a fixed buffer will not do.
- Use `defer` / `errdefer` consistently.

### Errors
- Return `!T` / `!void`.
- `catch return` for non-critical failure paths.
- Avoid silent `catch {}` except known acceptable best-effort persistence cases.

### Concurrency
- Use `sync.SpinMutex` (per project rule); atomics for cross-thread scalar flags.
- Shared-state lock rules (including the one bounded I/O exception) are in `src/AGENTS.md`.

### build.zig
- The compiler must exactly match `build.zig.zon`'s `minimum_zig_version`; `build.zig` rejects other versions.
- Keep link/backend choices explicit (`use_llvm`/`use_lld`, see constraint above).
- Resolve native headers through the target toolchain and system-library discovery, not a hardcoded `/usr/include`.
- Avoid global-machine assumptions; prefer project-local cache/config for reproducible test runs.
- Configure cache locations through Zig's CLI or environment. CI uses `ZIG_GLOBAL_CACHE_DIR` to keep shared compiler artifacts inside the cached workspace directory.
- The default target is the baseline CPU model (an explicit `-Dcpu` still overrides), so artifacts do not vary with the build host's CPU features.

## References

- `CLAUDE.md` is a symlink to this file.
- Longer design notes (if needed) are in `docs/`.
- `THIRD-PARTY-NOTICES.md` lists every vendored or declared dependency with its
  version, source, and license. Update it in the same change that bumps or
  re-vendors one.
- Consumer release notes and upgrade steps are in `README.md` under "Release notes and upgrades".

# DOX framework

- DOX is highly performant AGENTS.md hierarchy installed here
- Agent must follow DOX instructions across any edits

## Core Contract

- AGENTS.md files are binding work contracts for their subtrees
- Work products, source materials, instructions, records, assets, and durable docs must stay understandable from the nearest applicable AGENTS.md plus every parent AGENTS.md above it

## Read Before Editing

1. Read the root AGENTS.md
2. Identify every file or folder you expect to touch
3. Walk from the repository root to each target path
4. Read every AGENTS.md found along each route
5. If a parent AGENTS.md lists a child AGENTS.md whose scope contains the path, read that child and continue from there
6. Use the nearest AGENTS.md as the local contract and parent docs for repo-wide rules
7. If docs conflict, the closer doc controls local work details, but no child doc may weaken DOX

Do not rely on memory. Re-read the applicable DOX chain in the current session before editing.

## Update After Editing

Every meaningful change requires a DOX pass before the task is done.

Update the closest owning AGENTS.md when a change affects:

- purpose, scope, ownership, or responsibilities
- durable structure, contracts, workflows, or operating rules
- required inputs, outputs, permissions, constraints, side effects, or artifacts
- user preferences about behavior, communication, process, organization, or quality
- AGENTS.md creation, deletion, move, rename, or index contents

Update parent docs when parent-level structure, ownership, workflow, or child index changes. Update child docs when parent changes alter local rules. Remove stale or contradictory text immediately. Small edits that do not change behavior or contracts may leave docs unchanged, but the DOX pass still must happen.

Closeout, once per change: re-check the changed paths against the DOX chain, update the nearest owning doc plus any affected parent or child, refresh every affected Child DOX Index, run the existing verification, and name any doc left unchanged and why.

## Hierarchy

- Root AGENTS.md is the DOX rail: project-wide instructions, global preferences, durable workflow rules, and the top-level Child DOX Index
- Child AGENTS.md files own domain-specific instructions and their own Child DOX Index
- Each parent explains what its direct children cover and what stays owned by the parent
- The closer a doc is to the work, the more specific and practical it must be

## Child Doc Shape

- Create a child AGENTS.md when a folder becomes a durable boundary with its own purpose, rules, responsibilities, workflow, materials, or quality standards
- Work Guidance must reflect the current standards of the project or user instructions; if there are no specific standards or instructions yet, leave it empty
- Verification must reflect an existing check; if no verification framework exists yet, leave it empty and update it when one exists

Default section order:
- Purpose
- Ownership
- Local Contracts
- Work Guidance
- Verification
- Child DOX Index

## Style

- Keep docs concise, current, and operational
- Document stable contracts, not diary entries
- Put broad rules in parent docs and concrete details in child docs
- Prefer direct bullets with explicit names
- Do not duplicate rules across many files unless each scope needs a local version
- Delete stale notes instead of explaining history
- Trim obvious statements, repeated rules, misplaced detail, and warnings for risks that no longer exist

## User Preferences

When the user requests a durable behavior change, record it here or in the relevant child AGENTS.md

## Child DOX Index

- [src/AGENTS.md](src/AGENTS.md): Zig core: VM model, persistence, QEMU/QMP, HTTP server +
  remote daemon, leaf utils, the module map and source-local contracts. Children:
  - [src/hv/AGENTS.md](src/hv/AGENTS.md): hypervisor process-lifecycle dispatch table.
  - [src/web/AGENTS.md](src/web/AGENTS.md): embedded web UI (page shell, tokens, vendored libs).
    - [src/web/ui/AGENTS.md](src/web/ui/AGENTS.md): Preact + Tailwind v4 source, bundled to `dist/`.
- [tests/AGENTS.md](tests/AGENTS.md): standalone integration/e2e suites (Playwright,
  shell API/vmrun) that drive the built binary; distinct from the in-module unit/fuzz tests.

Owned by the parent (no child doc): `docs/` (design notes, DESIGN/PRD/GAP-ANALYSIS/
TEST-COVERAGE/WEB-UI-CUJS/TODO/VIDEO-PIPELINE; reference material, not contracts), `reference/`
(read-only external material: VMware WS7), and the root build files (`build.zig`,
`build.zig.zon`, `package.json`, `playwright.config.ts`).
