//! zebrac build graph. Default: native ReleaseFast binary.

const std = @import("std");

const linux_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86, .os_tag = .linux },
    .{ .cpu_arch = .x86_64, .os_tag = .linux },
    .{ .cpu_arch = .aarch64, .os_tag = .linux },
    .{ .cpu_arch = .riscv64, .os_tag = .linux },
};

const test_roots = [_][]const u8{
    "src/main.zig",
    "src/progress.zig",
    "src/argv_parse.zig",
    "src/help.zig",
    "src/stats.zig",
    "src/launch.zig",
};

const Mode = std.builtin.OptimizeMode;
const FmtPaths = @FieldType(std.Build.Step.Fmt.Options, "paths");
const is_zig_016 = @hasField(Mode, "ReleaseFast");
const ship_optimize: Mode = if (is_zig_016) .ReleaseFast else .fast;
const debug_optimize: Mode = if (is_zig_016) .Debug else .debug;

fn addZebrac(
    b: *std.Build,
    root_source: std.Build.LazyPath,
    resolved_target: std.Build.ResolvedTarget,
    optimize: Mode,
    strip: bool,
    omit_frame_pointer: bool,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "zebrac",
        .root_module = b.createModule(.{
            .root_source_file = root_source,
            .target = resolved_target,
            .optimize = optimize,
            .strip = strip,
            .omit_frame_pointer = omit_frame_pointer,
        }),
    });
}

fn addModuleTests(
    b: *std.Build,
    source: []const u8,
    host: std.Build.ResolvedTarget,
    optimize: Mode,
) *std.Build.Step.Run {
    const mod = b.createModule(.{
        .root_source_file = b.path(source),
        .target = host,
        .optimize = optimize,
    });
    return b.addRunArtifact(b.addTest(.{ .root_module = mod }));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(
        Mode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseFast)",
    ) orelse ship_optimize;
    const strip = b.option(bool, "strip", "Strip debug info from the binary") orelse (optimize != debug_optimize);
    const omit_frame_pointer = b.option(bool, "omit-frame-pointer", "Omit frame pointers") orelse (optimize != debug_optimize);

    const root_source = b.path("src/main.zig");
    b.installArtifact(addZebrac(b, root_source, target, optimize, strip, omit_frame_pointer));

    const fmt_paths: FmtPaths = if (is_zig_016)
        &.{ "build.zig", "src" }
    else
        &.{ b.path("build.zig"), b.path("src") };
    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    const fmt_step = b.step("fmt", "zig fmt --check on build.zig and src/");
    fmt_step.dependOn(&fmt_check.step);

    const test_step = b.step("test", "Run Debug unit tests");
    var debug_test_runs: [test_roots.len]*std.Build.Step.Run = undefined;
    for (test_roots, 0..) |src, i| {
        debug_test_runs[i] = addModuleTests(b, src, target, debug_optimize);
        test_step.dependOn(&debug_test_runs[i].step);
    }

    const release_test_step = b.step("test-release", "Run ReleaseFast unit tests");
    var release_test_runs: [test_roots.len]*std.Build.Step.Run = undefined;
    for (test_roots, 0..) |src, i| {
        release_test_runs[i] = addModuleTests(b, src, target, ship_optimize);
        release_test_step.dependOn(&release_test_runs[i].step);
    }

    const ci = b.step("ci", "zig fmt --check plus Debug and ReleaseFast unit tests");
    ci.dependOn(&fmt_check.step);
    for (debug_test_runs) |run| ci.dependOn(&run.step);
    for (release_test_runs) |run| ci.dependOn(&run.step);

    const release = b.step("release", "ReleaseFast stripped binaries for all Linux targets");
    for (linux_targets) |q| {
        const resolved = b.resolveTargetQuery(q);
        const bin = addZebrac(b, root_source, resolved, ship_optimize, true, true);
        const t = resolved.result;
        const install = b.addInstallArtifact(bin, .{
            .dest_dir = .{ .override = .prefix },
            .dest_sub_path = b.fmt("{s}-{s}-{s}", .{
                @tagName(t.cpu.arch), @tagName(t.os.tag), bin.name,
            }),
        });
        release.dependOn(&install.step);
    }

    const preflight = b.step("preflight", "fmt --check plus Debug and ReleaseFast unit tests");
    preflight.dependOn(ci);
}
