# Change and verification ledger

Append dated changes with their request, evidence, and verification.

## 2026-10-22: license and private security reporting

The user selected GPL-3.0-or-later for Hangar and requested security scanner
enrollment. Added the GPL version 3 text, an explicit or-later grant in
`README.md`, package metadata, and the security mailbox in `SECURITY.md`.
Third-party notices remain unchanged. Included the license in Zig package
paths. Verified the license text against the existing Katamaran license and
reviewed the diff. No runtime code changed.

## 2026-10-22: documentation ownership

Recorded license, reporting and ledger ownership in `AGENTS.md`, matching
the published `LICENSE`, `README.md`, and `SECURITY.md`. Checked the diff.

## 2026-12-12: Zig 0.17.1 migration

Pinned Zig 0.17.1 in the package manifest and CI. Reviewed Zig's download and
news indexes, the 0.15.0 tag, the 0.15.1, 0.16.0 and 0.17.0 release notes,
the 0.15.0–0.15.1, 0.15.1–0.15.2 and 0.17.0–0.17.1 upstream tag ranges,
and the 0.17.1 language, build and standard library references.

Updated array initialization, enum reflection, formatting, sentinel
allocation, byte search, and filesystem path helpers. Made the IPv4 loopback
and WebSocket masking byte order explicit for Zig 0.17's revised bit casts.
Moved the libvncclient includes to the pinned translate-c package and updated
the WebUI pins to the first compatible upstream revision. The build uses lazy
paths for installed executables and lets Zig manage its cache locations.
ShellCheck 0.12 checks pass with the existing rule set.

Verified cold dependency resolution, native executable links, ARM64 Linux
cross-links, 47 s390x network tests under QEMU, and the isolated API and vmrun
suites (33 and 27 checks). Bun lint, typecheck, and all 124 unit tests passed.
The full native check passed all 134 steps with 4,778 unit and fuzz test passes
and one skip. A repeat after the byte-order edits passed all steps with 186
tests rerun and the other successful steps cached.
The H.264 pixel check and bulk-delete timing check reproduced on a clean
Zig 0.16.0 baseline with the same browser and isolation.

The closest DOX contracts were updated in the root and `src/AGENTS.md`.
The hypervisor, embedded web, UI source, and test contracts still apply to
their existing scopes and verification workflows.

## 2026-12-12: Hangar v0.7.0

Prepared the next minor release after the published v0.6.0 on the canonical
`maci0/hangar` repository. Synchronized the package metadata, executable
versions, CLI assertions, and README release notes. CI dependency setup uses
the runner's signed Ubuntu feeds after an unrelated Microsoft feed returned
HTTP 403. The existing build and verification gates apply to the release.
Moved frozen Bun dependency installation before the build after the clean CI
checkout failed to resolve Preact during web bundling.
