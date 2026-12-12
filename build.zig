//! Build the Hangar executables and register local verification steps.

const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    if (comptime !std.mem.eql(u8, @import("builtin").zig_version_string, @import("build.zig.zon").minimum_zig_version)) @compileError("Use the Zig version declared in build.zig.zon");

    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});

    // ── zig-webui Desktop App ──
    const zig_webui_dep = b.dependency("zig_webui", .{
        .target = target,
        .optimize = optimize,
        .is_static = true,
    });
    const webui_mod = zig_webui_dep.module("webui");

    const webui_app_mod = b.createModule(.{
        .root_source_file = b.path("src/webui_app.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "webui", .module = webui_mod },
        },
    });
    webui_app_mod.link_libc = true;

    const webui_app = b.addExecutable(.{
        .name = "hangar-webui",
        .root_module = webui_app_mod,
        .use_llvm = true,
        .use_lld = true,
    });
    const install_webui_app = b.addInstallArtifact(webui_app, .{});
    b.getInstallStep().dependOn(&install_webui_app.step);

    const webui_run = b.step("webui", "Run webui desktop app");
    const webui_run_cmd = b.addRunFile(b.graph.path(.install_bin, webui_app.out_filename));
    webui_run_cmd.step.dependOn(&install_webui_app.step);
    webui_run.dependOn(&webui_run_cmd.step);

    // ── Web Backend ──
    const vnc_bindings: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "vnc_bindings",
        .c_source_file = b.path("src/vnc_client.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{ .name = "libvncclient" }},
    });
    const web_mod = b.createModule(.{ .root_source_file = b.path("src/web_server.zig"), .target = target, .optimize = optimize });

    web_mod.link_libc = true;
    web_mod.addImport("vnc_bindings", vnc_bindings.mod);
    const web_exe = b.addExecutable(.{ .name = "hangar-web", .root_module = web_mod, .use_llvm = true, .use_lld = true });
    // The UI bundle (src/web/dist) is @embedFile'd, so it must exist before the exe compiles.
    const build_ui = b.addSystemCommand(&.{ "bun", "scripts/build-web.ts" });
    web_exe.step.dependOn(&build_ui.step);
    const install_web_exe = b.addInstallArtifact(web_exe, .{});
    b.getInstallStep().dependOn(&install_web_exe.step);

    const web_run = b.step("web", "Run web frontend");
    const web_cmd = b.addRunFile(b.graph.path(.install_bin, web_exe.out_filename));
    web_cmd.step.dependOn(&install_web_exe.step);
    web_run.dependOn(&web_cmd.step);

    // ── vmrun CLI ──
    const vmrun_mod = b.createModule(.{ .root_source_file = b.path("src/vmrun.zig"), .target = target, .optimize = optimize });
    vmrun_mod.link_libc = true;
    const vmrun_exe = b.addExecutable(.{ .name = "vmrun", .root_module = vmrun_mod, .use_llvm = true, .use_lld = true });
    for ([_]*std.Build.Step.Compile{ webui_app, web_exe, vmrun_exe }) |exe| exe.pie = true;
    const install_vmrun_exe = b.addInstallArtifact(vmrun_exe, .{});
    b.getInstallStep().dependOn(&install_vmrun_exe.step);

    // ── Unit tests ──
    const test_step = b.step("test", "Run the hermetic unit + fuzz test suite");
    // -Dtest-filter=<substring> narrows `test` and every `test-unit-<module>`
    // step to the matching test names, for a single-test edit loop.
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};
    const test_mods = [_][]const u8{ "vm", "persist", "qmp", "qemu", "vnet", "fbmath", "snapparse", "ovf", "autoprotect", "sync", "usock", "appio", "transport", "ws", "web_server", "vmrun", "urlencode", "vnc_client", "hv_qemu_backend_test", "hv_interface_test", "form_parsers", "path_helpers", "appstate", "appstate_test", "catalog", "framebuffer", "httpreq", "wlog", "snapshots", "migrate", "disk", "cdrom", "guestagent", "httpresp", "streams", "auth", "netutil", "wsproxy", "vmrender", "webui_app", "dbusdisplay", "hostinfo" };
    for (test_mods) |mod| {
        const src_path = b.fmt("src/{s}.zig", .{mod});
        const tm = b.createModule(.{ .root_source_file = b.path(src_path), .target = target, .optimize = optimize });
        tm.link_libc = true;
        if (std.mem.eql(u8, mod, "vnc_client") or std.mem.eql(u8, mod, "framebuffer") or std.mem.eql(u8, mod, "web_server")) {
            tm.addImport("vnc_bindings", vnc_bindings.mod);
        }
        if (std.mem.eql(u8, mod, "webui_app")) {
            tm.addImport("webui", webui_mod);
        }
        const tests = b.addTest(.{ .root_module = tm, .use_llvm = true, .use_lld = true, .filters = test_filters });
        tests.step.dependOn(&build_ui.step);
        const run_tests = b.addRunArtifact(tests);
        const module_test = b.step(b.fmt("test-unit-{s}", .{mod}), b.fmt("Run {s} module tests (including imported tests)", .{mod}));
        module_test.dependOn(&run_tests.step);
        test_step.dependOn(&run_tests.step);
    }
    // HV interface tests: compiled via wrapper at src/ so that
    // @import("../vm.zig") inside hv/interface.zig resolves within
    // the module root (src/).
    // Already covered by hv_interface_test in test_mods above.

    // ── Web UI E2E tests (Playwright) ──
    // Per AGENTS.md, every user-facing workflow has a Playwright e2e test in
    // tests/e2e. Playwright launches the built binary itself (see
    // playwright.config.ts); we only need the binary installed first. Requires
    // `bun install` and `bun run e2e:install` (Chromium) to have been run once.
    // Standalone (not in the umbrella `test` step): Playwright needs `bun
    // install` + a downloaded Chromium, so depending on it would make the
    // canonical `zig build test` non-hermetic and fail on a clean checkout. Keep
    // `zig build test` to the hermetic unit + fuzz suite; run e2e explicitly.
    const web_e2e = b.step("web-e2e", "Web UI end-to-end tests (Playwright)");
    const e2e_prereq = b.addSystemCommand(&.{
        "bash",           "-euo", "pipefail", "-c",
        \\test -f node_modules/@playwright/test/cli.js || {
        \\  echo "web-e2e needs the repo-local Playwright runner; run 'bun install --frozen-lockfile' (and 'bun run e2e:install' for Chromium) first." >&2
        \\  exit 1
        \\}
        ,
        "web-e2e-prereq",
    });
    web_e2e.dependOn(&e2e_prereq.step);
    const web_e2e_cmd = b.addSystemCommand(&.{ "bun", "./node_modules/@playwright/test/cli.js", "test" });
    web_e2e_cmd.step.dependOn(&install_web_exe.step);
    web_e2e.dependOn(&web_e2e_cmd.step);

    // ── Shell integration tests (standalone; not in the umbrella) ──
    // They spawn a real daemon on a temp port + $HOME and exercise the HTTP API
    // and the vmrun CLI end to end. Kept out of `test` so the umbrella stays
    // fast/deterministic, but exposed as build steps so they don't rot.
    const api_test = b.step("test-api", "HTTP API integration test (tests/test_web_api.sh)");
    const api_cmd = b.addSystemCommand(&.{ "bash", "tests/test_web_api.sh" });
    api_cmd.step.dependOn(&install_web_exe.step);
    api_test.dependOn(&api_cmd.step);

    const vmrun_test = b.step("test-vmrun", "vmrun CLI integration test (tests/test_vmrun.sh)");
    const vmrun_cmd = b.addSystemCommand(&.{ "bash", "tests/test_vmrun.sh" });
    vmrun_cmd.step.dependOn(&install_web_exe.step);
    vmrun_test.dependOn(&vmrun_cmd.step);

    // ── Static analysis (also enforced as blocking CI steps) ──
    // fmt-check / lint-* scope to git-tracked files so vendored code (zig-pkg/,
    // src/web bundles) and scratch trees are never formatted or flagged.
    const fmt_check = b.step("fmt-check", "Check formatting and AST validity of tracked Zig sources (zig fmt)");
    const fmt_cmd = b.addSystemCommand(&.{
        "bash", "-euo", "pipefail", "-c", "git ls-files -z '*.zig' '*.zon' | xargs -0 \"$1\" fmt --check --ast-check", "fmt-check",
    });
    fmt_cmd.addFileArg(.zig_exe);
    fmt_check.dependOn(&fmt_cmd.step);

    const lint_shell = b.step("lint-shell", "Lint shell scripts (shellcheck)");
    // Same git-tracked scoping as fmt-check: a newly added .sh is covered
    // automatically instead of silently falling outside a hardcoded list.
    const lint_shell_cmd = b.addSystemCommand(&.{
        "bash", "-euo", "pipefail", "-c", "git ls-files -z '*.sh' | xargs -0 shellcheck --norc --enable=add-default-case,avoid-negated-conditions,avoid-nullary-conditions,check-extra-masked-returns,check-set-e-suppressed,check-unassigned-uppercase,deprecate-which,quote-safe-variables,require-double-brackets,useless-use-of-cat",
    });
    lint_shell.dependOn(&lint_shell_cmd.step);

    // CI workflow YAML is the one tracked non-Zig, non-shell language, so it
    // gets a gate too. The config path is passed explicitly (yamllint otherwise
    // falls back to a machine-local config) and --no-warnings makes every rule
    // in .yamllint blocking, so "warning" can never scroll by unnoticed.
    const lint_yaml = b.step("lint-yaml", "Lint tracked YAML (yamllint)");
    const lint_yaml_cmd = b.addSystemCommand(&.{
        "bash",      "-euo", "pipefail", "-c",
        \\git ls-files -z '*.yml' '*.yaml' |
        \\xargs -0rn1 yamllint --no-warnings -c "$1"
        ,
        "lint-yaml",
    });
    lint_yaml_cmd.addFileArg(b.path(".yamllint"));
    lint_yaml.dependOn(&lint_yaml_cmd.step);

    const cli_test = b.step("test-cli", "Check CLI help/version output and write failures without a daemon");
    for ([_]*std.Build.Step.Compile{ vmrun_exe, web_exe, webui_app }) |exe| {
        const cli_cmd = b.addSystemCommand(&.{
            "bash",     "-euo", "pipefail", "-c",
            \\for flag in --help --version; do
            \\  output=$("$1" "$flag")
            \\  test -n "$output"
            \\  for sink in full closed; do
            \\    rc=0
            \\    if [ "$sink" = full ]; then
            \\      "$1" "$flag" >/dev/full 2>/dev/null || rc=$?
            \\    else
            \\      "$1" "$flag" >&- 2>/dev/null || rc=$?
            \\    fi
            \\    test "$rc" -eq 1
            \\  done
            \\done
            ,
            "test-cli",
        });
        cli_cmd.addArtifactArg2(exe, .{});
        cli_cmd.setEnvironmentVariable("NO_COLOR", "1");
        cli_cmd.setEnvironmentVariable("TERM", "dumb");
        cli_test.dependOn(&cli_cmd.step);
    }

    const client_help_test = b.addSystemCommand(&.{
        "bash",          "-euo", "pipefail", "-c",
        \\help=$("$1" --help 2>/dev/null)
        \\[[ "$help" == *'local vm-<idx>.ova'* ]]
        \\[[ "$help" == *"daemon's host, not the client"* ]]
        \\[[ "$help" == *'Stdout contains a status line, not the archive.'* ]]
        \\for command in list create start stop restart clone linked-clone delete suspend pause resume shutdown reset rename resize cd eject compact diskinfo guestinfo quickstart set cad import export log info migrate status; do
        \\  output=$(timeout 3 "$1" unix:///dev/null "$command" --help 2>/dev/null)
        \\  [[ "$output" == "$help" ]]
        \\done
        \\for subcommand in list take revert delete; do
        \\  output=$(timeout 3 "$1" unix:///dev/null snapshot "$subcommand" --help 2>/dev/null)
        \\  [[ "$output" == "$help" ]]
        \\done
        \\version=$("$1" --version)
        \\args=()
        \\for ((i=0; i<32; i++)); do
        \\  args+=(extra)
        \\  for flag in help -h --help -v --version; do
        \\    output=$(timeout 3 "$1" unix:///dev/null list "${args[@]}" "$flag" 2>/dev/null)
        \\    case "$flag" in
        \\      -v|--version) [[ "$output" == "$version" ]] ;;
        \\      *) [[ "$output" == "$help" ]] ;;
        \\    esac
        \\  done
        \\done
        \\rc=0
        \\output=$(timeout 3 "$1" unix:///dev/null list "${args[@]}" 2>&1) || rc=$?
        \\test "$rc" -eq 2
        \\[[ "$output" == "Error: too many arguments for 'list' (run with --help for usage)" ]]
        ,
        "test-cli-help",
    });
    client_help_test.addArtifactArg2(vmrun_exe, .{});
    client_help_test.setEnvironmentVariable("NO_COLOR", "1");
    client_help_test.setEnvironmentVariable("TERM", "dumb");
    cli_test.dependOn(&client_help_test.step);

    const client_config_test = b.addSystemCommand(&.{
        "bash",            "-euo", "pipefail", "-c",
        \\for key in '' 'two words' $'key\n' $'key\r' $'key\t' 'sécret' "$(printf '%065d' 0)"; do
        \\  export KV_API_KEY="$key"
        \\  rc=0
        \\  output=$(timeout 3 "$1" unix:///dev/null list 2>&1) || rc=$?
        \\  test "$rc" -eq 1
        \\  [[ "$output" == 'Error: KV_API_KEY must be 1-64 bytes of printable ASCII (no spaces or control characters)' ]]
        \\  output=$("$1" --help)
        \\  test -n "$output"
        \\done
        ,
        "test-cli-config",
    });
    client_config_test.addArtifactArg2(vmrun_exe, .{});
    cli_test.dependOn(&client_config_test.step);

    const clispec_test = b.addSystemCommand(&.{
        "bash",         "-euo", "pipefail", "-c",
        \\schema=$("$1" schema)
        \\printf '%s' "$schema" | grep -q '"clispec":"0.3"'
        \\printf '%s' "$schema" | grep -q '"version":"0.7.0"'
        \\printf '%s' "$schema" | grep -q '"piped":"text"'
        \\printf '%s' "$schema" | grep -q '"name":"list"'
        \\printf '%s' "$schema" | grep -q '"name":"snapshot list"'
        \\filtered=$("$1" schema list)
        \\printf '%s' "$filtered" | grep -q '"name":"list"'
        \\if printf '%s' "$filtered" | grep -q '"name":"create"'; then exit 1; fi
        \\text=$("$1" -o text schema)
        \\printf '%s' "$text" | grep -q '"clispec":"0.3"'
        \\ver=$("$1" -o json --version)
        \\test "$ver" = '{"version":"0.7.0"}'
        \\plain=$("$1" -o text --version)
        \\test "$plain" = 'vmrun 0.7.0'
        \\help=$("$1" --help)
        \\printf '%s' "$help" | grep -q 'schema'
        \\rc=0
        \\err=$("$1" -o json schema nope 2>&1 >/dev/null) || rc=$?
        \\test "$rc" -eq 2
        \\last=$(printf '%s\n' "$err" | tail -n 1)
        \\test "$last" = '{"error":{"kind":"usage","message":"invalid arguments"}}'
        \\rc=0
        \\bad=$("$1" -o nope 2>&1 >/dev/null) || rc=$?
        \\test "$rc" -eq 2
        \\if printf '%s' "$bad" | grep -q '^{"error":'; then exit 1; fi
        ,
        "test-clispec",
    });
    clispec_test.addArtifactArg2(vmrun_exe, .{});
    clispec_test.setEnvironmentVariable("NO_COLOR", "1");
    clispec_test.setEnvironmentVariable("TERM", "dumb");
    cli_test.dependOn(&clispec_test.step);

    const check = b.step("check", "Run CI checks (build, format, shell/YAML/JS lint, unit + fuzz tests)");
    check.dependOn(cli_test);
    check.dependOn(b.getInstallStep());
    check.dependOn(fmt_check);
    check.dependOn(lint_shell);
    check.dependOn(lint_yaml);
    check.dependOn(test_step);
}
