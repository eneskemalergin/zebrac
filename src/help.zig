//! Owns zebrac's version, help text, sample limits, and run notes.
//!
//! Help goes to stdout, and notes go to stderr. Checks at compile time keep every help
//! line within the wrap width, and keep the sample cap and the nine metric names in the
//! text equal to those in the code.

const std = @import("std");

pub const version = "0.6.7";

pub const max_samples_cap: u64 = 10_000;
const wrap_width: usize = 78;

pub const one_sample_note = "one sample per command; it cannot show spread";

pub const SampleLimitsError = error{
    MinSamplesZero,
    MaxSamplesZero,
    MinSamplesExceedsMax,
};

pub fn validateSampleLimits(min_samples: u64, max_samples: u64) SampleLimitsError!void {
    if (min_samples == 0) return error.MinSamplesZero;
    if (max_samples == 0) return error.MaxSamplesZero;
    if (min_samples > max_samples) return error.MinSamplesExceedsMax;
}

pub fn errorMessage(err: SampleLimitsError) []const u8 {
    return switch (err) {
        error.MinSamplesZero => "--min-samples must be at least 1",
        error.MaxSamplesZero => "--max-samples must be at least 1",
        error.MinSamplesExceedsMax => "--min-samples cannot be greater than --max-samples",
    };
}

pub fn printRunNotes(w: *std.Io.Writer, notes: []const []const u8) !void {
    if (notes.len == 0) return;
    try w.print("note:\n", .{});
    for (notes) |line| try w.print("  {s}\n", .{line});
    try w.flush();
}

pub const short_usage =
    \\Usage: zebrac [options] <command> [<command> ...]
    \\
    \\Run 'zebrac --help' for full usage.
    \\
;

const max_samples_hard_cap_phrase = std.fmt.comptimePrint("hard cap {d}", .{max_samples_cap});
const max_samples_default_bracket = std.fmt.comptimePrint("[{d}]", .{max_samples_cap});

const usage_rest =
    \\Linux only. Runs each command many times and reports wall time, peak
    \\memory, page faults, and five CPU counters.
    \\
    \\Fork of poop by Andrew Kelley: https://github.com/andrewrk/poop
    \\
    \\Usage:
    \\  zebrac [options] <command> [<command> ...]
    \\
    \\Commands:
    \\  One program and its arguments, written as a single string. Zebrac
    \\  starts it directly, without a shell (see Quoting). With two or more
    \\  commands, the first is the baseline.
    \\
    \\  Zebrac waits only for the program it starts. Work that the program
    \\  leaves in the background can overlap later samples.
    \\
    \\  All runs share zebrac's standard input, and the first run that reads
    \\  it uses it up. With --input, every run reads the file from its start.
    \\
    \\What gets measured, in every run:
    \\  wall_time         from just before the start until the program ends
    \\  peak_rss          largest memory of one process, not their sum
    \\  minor_faults      page faults without I/O
    \\  major_faults      page faults with I/O; the table leaves the row out
    \\                    when every command has none
    \\  cpu_cycles        the CPU counters cover user-mode work only
    \\  instructions
    \\  cache_references  usually the last-level cache, but this differs
    \\  cache_misses      between CPUs, so compare on one machine only
    \\  branch_misses
    \\
    \\  Memory and faults include children that the program waited for.
    \\
    \\Sampling:
    \\  Commands run in rounds. Each round runs every command once, in a
    \\  changing order. Warmup rounds come first and are not measured.
    \\
    \\  Rounds go on until --min-samples and --duration are both reached, or
    \\  until --max-samples (hard cap 10000). With several commands, the time
    \\  budget is --duration times their number. A round is always finished,
    \\  so every command gets the same number of samples. Equal limits give
    \\  an exact count.
    \\
    \\  With --prepare, one more command runs before every run, warmups
    \\  included. It is not measured, but its time is part of the budget.
    \\
    \\Options:
    \\  Sampling:
    \\    -d, --duration <ms>      time budget per command [5000]
    \\    -i, --min-samples <n>    minimum measured runs per command [6]
    \\    -a, --max-samples <n>    maximum measured runs per command [10000]
    \\    -w, --warmup <n>         unmeasured runs before sampling [3]
    \\    --input <file>           standard input of every run
    \\    --prepare <command>      run this before every run, unmeasured
    \\    -f, --allow-failures     keep runs that exit with an error, count
    \\                             them, and print the first one's stderr
    \\
    \\  Output:
    \\    --color <mode>           auto, never, or ansi [auto]
    \\    -q, --quiet              no progress bar or results table
    \\    --json [<path>]          write results JSON [zebrac-results.json]
    \\    --json=<path>            same as --json <path>
    \\    --samples                with --json: add every measured sample
    \\
    \\  Other:
    \\    --                       end options; following args are commands
    \\    -h, --help               show this help
    \\    --version                show version
    \\
    \\Quoting (command strings, not zebrac flags):
    \\  'literal'     no escapes inside
    \\  "literal"     no escapes inside
    \\  foo\ bar      backslash escapes the next character (outside quotes)
    \\  $VAR, backticks, and globs stay literal. Pipes and redirects do not run.
    \\
    \\Comparison (two or more commands):
    \\  Each command is compared with the first one inside every round. The
    \\  change is the typical ratio of the two values: +N% is more of that
    \\  measurement, -N% is less. It can differ from the ratio of the two
    \\  printed means. Only for wall_time does more always mean slower.
    \\
    \\  About 95 of 100 such 95% ranges hold the true change. A range that
    \\  holds 0% shows no clear difference. It needs 6 samples, and it is not
    \\  widened when several commands are compared.
    \\
    \\  n/a means that a value cannot be computed: with fewer than two
    \\  samples, or for a change when any round has a 0.
    \\
    \\Environment:
    \\  NO_COLOR          if set (even empty), disables color in auto mode
    \\  CLICOLOR_FORCE    if set (even empty), forces color in auto mode
    \\
    \\Requirements:
    \\  Linux. The CPU counters need kernel.perf_event_paranoid at 2 or
    \\  lower, and virtual machines and containers often hide them. Without
    \\  some or all of them, zebrac says why and reports the rest.
    \\
    \\Examples:
    \\  zebrac ./app-old ./app-new
    \\  zebrac --duration 2000 --warmup 5 './myapp --flag'
    \\  zebrac "'./build/my app'" "'./build/my app' --release"
    \\  zebrac --input data.txt 'gzip -c' 'zstd -c'
    \\  zebrac --prepare 'rm -f out' './pack-old out' './pack-new out'
    \\  zebrac --json -- './myapp'
    \\  zebrac --quiet --json ./ci.json './myapp'
    \\
    \\zebrac: https://github.com/eneskemalergin/zebrac
    \\
;

pub const version_line: []const u8 = "zebrac " ++ version ++ "\n";
pub const usage_text: []const u8 = version_line ++ usage_rest;

comptime {
    @setEvalBranchQuota(100_000);
    assertMaxLineWidth(usage_text, wrap_width);
    assertMaxLineWidth(short_usage, wrap_width);

    if (std.mem.indexOf(u8, usage_rest, max_samples_hard_cap_phrase) == null)
        @compileError("usage_rest hard-cap phrase must match max_samples_cap");
    if (std.mem.indexOf(u8, usage_rest, max_samples_default_bracket) == null)
        @compileError("usage_rest --max-samples default must match max_samples_cap");

    const measured_metrics = [_][]const u8{
        "wall_time",     "peak_rss",     "minor_faults",     "major_faults",
        "cpu_cycles",    "instructions", "cache_references", "cache_misses",
        "branch_misses",
    };
    for (measured_metrics) |name| {
        if (std.mem.indexOf(u8, usage_rest, name) == null)
            @compileError(std.fmt.comptimePrint("usage_rest must mention metric '{s}'", .{name}));
    }
}

fn assertMaxLineWidth(comptime text: []const u8, comptime max: usize) void {
    @setEvalBranchQuota(10_000);
    var line_start: usize = 0;
    while (line_start <= text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line = text[line_start..line_end];
        if (line.len > max) {
            @compileError(std.fmt.comptimePrint(
                "help line exceeds wrap_width ({d}): '{s}'",
                .{ max, line },
            ));
        }
        if (line_end == text.len) break;
        line_start = line_end + 1;
    }
}

// --- Tests ---

test "[unit] - [help text]: includes current commands, limits, and output rules" {
    const max_samples_cap_text = std.fmt.comptimePrint("{d}", .{max_samples_cap});
    const cases = [_]struct {
        haystack: []const u8,
        needle: []const u8,
    }{
        .{ .haystack = usage_text, .needle = version_line },
        .{ .haystack = usage_text, .needle = "first is the baseline" },
        .{ .haystack = usage_text, .needle = "waits only for the program it starts" },
        .{ .haystack = usage_text, .needle = "can overlap later samples" },
        .{ .haystack = usage_text, .needle = "every run reads the file from its start" },
        .{ .haystack = usage_text, .needle = "--input <file>" },
        .{ .haystack = usage_text, .needle = "--prepare <command>" },
        .{ .haystack = usage_text, .needle = "its time is part of the budget" },
        .{ .haystack = usage_text, .needle = "largest memory of one process, not their sum" },
        .{ .haystack = usage_text, .needle = "include children that the program waited for" },
        .{ .haystack = usage_text, .needle = "leaves the row out" },
        .{ .haystack = usage_text, .needle = "cover user-mode work only" },
        .{ .haystack = usage_text, .needle = "compare on one machine only" },
        .{ .haystack = usage_text, .needle = "Each round runs every command once" },
        .{ .haystack = usage_text, .needle = "both reached" },
        .{ .haystack = usage_text, .needle = "--duration times their number" },
        .{ .haystack = usage_text, .needle = "same number of samples" },
        .{ .haystack = usage_text, .needle = "Equal limits give" },
        .{ .haystack = usage_text, .needle = "count\n                             them, and print the first one's stderr" },
        .{ .haystack = usage_text, .needle = "--samples" },
        .{ .haystack = usage_text, .needle = "--version" },
        .{ .haystack = usage_text, .needle = "Pipes and redirects do not run" },
        .{ .haystack = usage_text, .needle = "typical ratio of the two values" },
        .{ .haystack = usage_text, .needle = "Only for wall_time" },
        .{ .haystack = usage_text, .needle = "About 95 of 100" },
        .{ .haystack = usage_text, .needle = "needs 6 samples" },
        .{ .haystack = usage_text, .needle = "fewer than two\n  samples" },
        .{ .haystack = usage_text, .needle = "any round has a 0" },
        .{ .haystack = usage_text, .needle = "NO_COLOR" },
        .{ .haystack = usage_text, .needle = "virtual machines and containers often hide" },
        .{ .haystack = usage_text, .needle = "zebrac says why and reports the rest" },
        .{ .haystack = usage_text, .needle = "zebrac --json -- './myapp'" },
        .{ .haystack = usage_text, .needle = "https://github.com/andrewrk/poop" },
        .{
            .haystack = usage_text,
            .needle = "zebrac \"'./build/my app'\" \"'./build/my app' --release\"",
        },
        .{ .haystack = usage_text, .needle = max_samples_cap_text },
        .{ .haystack = short_usage, .needle = "zebrac --help" },
    };

    for (cases) |c| {
        try std.testing.expect(std.mem.indexOf(u8, c.haystack, c.needle) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, usage_text, "likely slower") == null);
    try std.testing.expect(std.mem.indexOf(u8, usage_text, "likely faster") == null);
    try std.testing.expect(std.mem.indexOf(u8, usage_text, "zebrac './build/my app'") == null);
}

test "[unit] - [sample limits]: accepts and rejects the exact boundaries" {
    const ok_cases = [_]struct { min: u64, max: u64 }{
        .{ .min = 5, .max = max_samples_cap },
        .{ .min = 1, .max = 1 },
    };
    const err_cases = [_]struct {
        min: u64,
        max: u64,
        err: SampleLimitsError,
    }{
        .{ .min = 100, .max = 10, .err = error.MinSamplesExceedsMax },
        .{ .min = 0, .max = 0, .err = error.MinSamplesZero },
        .{ .min = 0, .max = 10, .err = error.MinSamplesZero },
        .{ .min = 5, .max = 0, .err = error.MaxSamplesZero },
    };

    for (ok_cases) |c| try validateSampleLimits(c.min, c.max);
    for (err_cases) |c| try std.testing.expectError(c.err, validateSampleLimits(c.min, c.max));

    try std.testing.expectEqualStrings(
        "--min-samples must be at least 1",
        errorMessage(error.MinSamplesZero),
    );
    try std.testing.expectEqualStrings(
        "--max-samples must be at least 1",
        errorMessage(error.MaxSamplesZero),
    );
    try std.testing.expectEqualStrings(
        "--min-samples cannot be greater than --max-samples",
        errorMessage(error.MinSamplesExceedsMax),
    );
}

test "[unit] - [run notes]: formats empty and populated note lists exactly" {
    var empty_buffer: [1]u8 = undefined;
    var empty_writer = std.Io.Writer.fixed(&empty_buffer);
    try printRunNotes(&empty_writer, &.{});
    try std.testing.expectEqualStrings("", empty_writer.buffered());

    var output_buffer: [64]u8 = undefined;
    var output_writer = std.Io.Writer.fixed(&output_buffer);
    try printRunNotes(&output_writer, &.{ "first", "second" });
    try std.testing.expectEqualStrings(
        "note:\n  first\n  second\n",
        output_writer.buffered(),
    );
}
