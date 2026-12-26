//! Runs the commands, collects one sample per execution, and writes the results.
//!
//! Every program starts directly, without a shell. Wall time begins before the spawn,
//! so fork and exec belong to it, and ends when wait4 returns. Each sample opens its own
//! group of five CPU counters.
//! Samples, saved stderr, and the progress buffer live in mappings that no child
//! inherits, and summaries are computed after the last program has ended. zebrac's own
//! memory therefore does not reach a measured program.
//! Stored values are raw: nanoseconds, bytes, and counts. The table goes to stdout;
//! progress, notes, and errors go to stderr. Linux only.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const process = std.process;
const PERF = std.os.linux.PERF;
const fd_t = std.posix.fd_t;
const progress = @import("progress.zig");
const argv_parse = @import("argv_parse.zig");
const help = @import("help.zig");
const launch = @import("launch.zig");
const stats = @import("stats.zig");
const Change = stats.Change;
const Measurement = stats.Measurement;

pub const std_options: std.Options = .{
    .signal_stack_size = if (std.debug.runtime_safety) 1 << 18 else null,
};

const max_stderr_bytes = 1024 * 1024;
const stream_io_buf_len: usize = 1024;
const json_file_buf_len: usize = 4096;
const stderr_pipe_read_scratch: usize = 4096;
const max_stderr_drain_per_poll: usize = max_stderr_bytes + stderr_pipe_read_scratch;
const default_json_output_path = "zebrac-results.json";
const default_duration_ms: u64 = 5000;
const default_min_samples: u64 = stats.min_rounds_for_range;
const default_warmup: usize = 3;
const perf_ioctl_skip_limit_min: u32 = 32;
const perf_ioctl_skip_limit_max: u32 = 1024;
const perf_paranoid_limit: i32 = 2;
const perf_read_total_time_enabled: u64 = 1 << 0;
const perf_read_total_time_running: u64 = 1 << 1;
var sigchld_notification_fd: std.atomic.Value(fd_t) = .init(-1);

// --- Collection memory ---

const DontForkMapping = struct {
    memory: []align(std.heap.page_size_min) u8,

    const SizeError = error{
        EmptyMapping,
        MappingSizeOverflow,
    };

    fn roundedLength(byte_len: usize) SizeError!usize {
        if (byte_len == 0) return error.EmptyMapping;
        const page_size = std.heap.pageSize();
        const padded = std.math.add(usize, byte_len, page_size - 1) catch
            return error.MappingSizeOverflow;
        return padded & ~(page_size - 1);
    }

    fn mapAnonymous(_: void, byte_len: usize) std.posix.MMapError![]align(std.heap.page_size_min) u8 {
        return std.posix.mmap(
            null,
            byte_len,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
    }

    fn applyDontFork(
        _: void,
        memory: []align(std.heap.page_size_min) u8,
    ) std.posix.MadviseError!void {
        try std.posix.madvise(memory.ptr, memory.len, std.os.linux.MADV.DONTFORK);
    }

    fn unmap(_: void, memory: []align(std.heap.page_size_min) u8) void {
        std.posix.munmap(memory);
    }

    fn initWith(
        byte_len: usize,
        context: anytype,
        comptime map_fn: anytype,
        comptime advise_fn: anytype,
        comptime unmap_fn: anytype,
    ) !DontForkMapping {
        const mapped_len = try roundedLength(byte_len);
        const memory = try map_fn(context, mapped_len);
        errdefer unmap_fn(context, memory);

        try advise_fn(context, memory);
        return .{ .memory = memory };
    }

    fn init(byte_len: usize) !DontForkMapping {
        return initWith(byte_len, {}, mapAnonymous, applyDontFork, unmap);
    }

    fn deinit(self: *DontForkMapping) void {
        std.posix.munmap(self.memory);
        self.* = undefined;
    }
};

const CollectionStorage = struct {
    samples: DontForkMapping,
    failure_capture: ?DontForkMapping,
    command_count: usize,
    max_samples: usize,

    const SizeError = error{CollectionSizeOverflow};

    fn checkedBytes(item_count: usize, item_size: usize) SizeError!usize {
        return std.math.mul(usize, item_count, item_size) catch
            error.CollectionSizeOverflow;
    }

    fn init(command_count: usize, max_samples_u64: u64, allow_failures: bool) !CollectionStorage {
        const max_samples = std.math.cast(usize, max_samples_u64) orelse
            return error.CollectionSizeOverflow;
        const sample_slots = std.math.mul(usize, command_count, max_samples) catch
            return error.CollectionSizeOverflow;
        const sample_bytes = try checkedBytes(sample_slots, @sizeOf(Sample));

        var samples = try DontForkMapping.init(sample_bytes);
        errdefer samples.deinit();

        var failure_capture: ?DontForkMapping = null;
        if (allow_failures) {
            const capture_slots = std.math.add(usize, command_count, 1) catch
                return error.CollectionSizeOverflow;
            const capture_bytes = try checkedBytes(capture_slots, max_stderr_bytes);
            failure_capture = try DontForkMapping.init(capture_bytes);
        }

        return .{
            .samples = samples,
            .failure_capture = failure_capture,
            .command_count = command_count,
            .max_samples = max_samples,
        };
    }

    fn deinit(self: *CollectionStorage) void {
        if (self.failure_capture) |*mapping| mapping.deinit();
        self.samples.deinit();
        self.* = undefined;
    }

    fn samplesFor(self: *CollectionStorage, command_index: usize) []Sample {
        std.debug.assert(command_index < self.command_count);
        const all_samples: [*]Sample = @ptrCast(@alignCast(self.samples.memory.ptr));
        const start = command_index * self.max_samples;
        return all_samples[start..][0..self.max_samples];
    }

    fn failureBuffersFor(
        self: *CollectionStorage,
        command_index: usize,
    ) struct { first: StderrCaptureBuf, second: StderrCaptureBuf } {
        std.debug.assert(command_index < self.command_count);
        const mapping = &self.failure_capture.?;
        const start = command_index * max_stderr_bytes;
        const spare_start = self.command_count * max_stderr_bytes;
        return .{
            .first = .{ .storage = mapping.memory[start..][0..max_stderr_bytes] },
            .second = .{ .storage = mapping.memory[spare_start..][0..max_stderr_bytes] },
        };
    }
};

// --- Commands and samples ---

const PerfMeasurement = struct {
    name: []const u8,
    config: PERF.COUNT.HW,
};

const perf_measurements = [_]PerfMeasurement{
    .{ .name = "cpu_cycles", .config = PERF.COUNT.HW.CPU_CYCLES },
    .{ .name = "instructions", .config = PERF.COUNT.HW.INSTRUCTIONS },
    .{ .name = "cache_misses", .config = PERF.COUNT.HW.CACHE_MISSES },
    .{ .name = "branch_misses", .config = PERF.COUNT.HW.BRANCH_MISSES },
    .{ .name = "cache_references", .config = PERF.COUNT.HW.CACHE_REFERENCES },
};

const Counters = std.StaticBitSet(perf_measurements.len);

fn counterIndex(comptime field: []const u8) ?usize {
    return for (perf_measurements, 0..) |measurement, i| {
        if (std.mem.eql(u8, measurement.name, field)) break i;
    } else null;
}

const Command = struct {
    raw_cmd: []const u8,
    argv: []const []const u8,
    program: launch.Program = .{},
    measurements: Measurements,
    samples: []Sample = &.{},
    sample_count: usize = 0,
    failed_sample_count: u64,
    stderr_capture: ?StderrCaptureBuf = null,
    stderr_capture_spare: ?StderrCaptureBuf = null,
    first_failure_sample: ?usize = null,
    first_failure_exit_code: u8 = 0,
    first_failure_stderr: ?StderrCapture = null,
    perf_setup_skip_count: u32 = 0,
    perf_setup_first_error: ?PerfSampleResetError = null,
    changes: ?Changes = null,

    const Changes = struct {
        wall_time: ?Change = null,
        cpu_time: ?Change = null,
        peak_rss: ?Change = null,
        minor_faults: ?Change = null,
        major_faults: ?Change = null,
        cpu_cycles: ?Change = null,
        instructions: ?Change = null,
        cache_references: ?Change = null,
        cache_misses: ?Change = null,
        branch_misses: ?Change = null,
    };

    const Measurements = struct {
        wall_time: Measurement,
        cpu_time: Measurement,
        peak_rss: Measurement,
        minor_faults: Measurement,
        major_faults: Measurement,
        cpu_cycles: ?Measurement,
        instructions: ?Measurement,
        cache_references: ?Measurement,
        cache_misses: ?Measurement,
        branch_misses: ?Measurement,
    };
};

const Sample = struct {
    wall_time: u64,
    cpu_time: u64 = 0,
    peak_rss: u64,
    minor_faults: u64,
    major_faults: u64,
    cpu_cycles: u64,
    instructions: u64,
    cache_references: u64,
    cache_misses: u64,
    branch_misses: u64,
    exit_code: u64 = 0,
};

// --- Table layout and numbers ---

const ColorMode = enum {
    auto,
    never,
    ansi,
};

const sep_mean: []const u8 = " ± ";
const sep_minmax: []const u8 = " … ";
const row_indent: usize = 2;
const col_gap: usize = 2;

const TableLayout = struct {
    name_w: usize,
    mean_w: usize,
    std_w: usize,
    min_w: usize,
    max_w: usize,
    outlier_count_w: usize = 0,
    outlier_share_w: usize = 0,
    change_w: usize,
    range_low_w: usize = 0,

    fn compute(
        measurements: Command.Measurements,
        changes: ?Command.Changes,
        with_change: bool,
        show_major_faults: bool,
        all_commands_have_two_samples: bool,
    ) TableLayout {
        var layout: TableLayout = .{
            .name_w = row_indent + visibleLen("measurement"),
            .mean_w = visibleLen("mean"),
            .std_w = visibleLen("σ"),
            .min_w = visibleLen("min"),
            .max_w = visibleLen("max"),
            .change_w = if (with_change) visibleLen("change") else 0,
        };
        var unit_buf: [32]u8 = undefined;
        var outlier_buf: [32]u8 = undefined;
        var change_buf: [64]u8 = undefined;

        inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
            if (rowOf(measurements, field, show_major_faults)) |m| {
                layout.name_w = @max(layout.name_w, row_indent + field.len);
                layout.mean_w = @max(layout.mean_w, measureUnit(&unit_buf, m.mean, m.unit));
                layout.std_w = @max(layout.std_w, measureUnit(&unit_buf, shownSpread(m), m.unit));
                layout.min_w = @max(layout.min_w, measureUnit(&unit_buf, @floatFromInt(m.min), m.unit));
                layout.max_w = @max(layout.max_w, measureUnit(&unit_buf, @floatFromInt(m.max), m.unit));
                layout.outlier_count_w = @max(layout.outlier_count_w, std.fmt.count("{d}", .{m.outlier_count}));
                layout.outlier_share_w = @max(layout.outlier_share_w, outlierShareText(&outlier_buf, m).len);
                if (with_change) {
                    const cell = ChangeCell.of(m, changes, field, all_commands_have_two_samples);
                    layout.change_w = @max(layout.change_w, visibleLen(cell.changeText(&change_buf)));
                    if (cell.range()) |range| {
                        layout.range_low_w = @max(layout.range_low_w, visibleLen(percentText(&change_buf, range.low)));
                    }
                }
            }
        }
        return layout;
    }

    fn computeReport(
        commands: []const Command,
        show_major_faults: bool,
        all_commands_have_two_samples: bool,
    ) TableLayout {
        const with_change = commands.len >= 2;
        var layout = compute(
            commands[0].measurements,
            null,
            with_change,
            show_major_faults,
            all_commands_have_two_samples,
        );
        for (commands[1..]) |command| {
            const next = compute(
                command.measurements,
                command.changes,
                with_change,
                show_major_faults,
                all_commands_have_two_samples,
            );
            inline for (comptime std.meta.fieldNames(TableLayout)) |field| {
                @field(layout, field) = @max(@field(layout, field), @field(next, field));
            }
        }
        return layout;
    }

    fn meanSepVis(self: TableLayout) usize {
        return self.name_w + col_gap + self.mean_w;
    }

    fn stdColEndVis(self: TableLayout) usize {
        return self.name_w + col_gap + self.mean_w + visibleLen(sep_mean) + self.std_w;
    }

    fn minSepVis(self: TableLayout) usize {
        return self.stdColEndVis() + col_gap + self.min_w;
    }

    fn minMaxColEndVis(self: TableLayout) usize {
        return self.minSepVis() + visibleLen(sep_minmax) + self.max_w;
    }

    fn outlierStartVis(self: TableLayout) usize {
        return self.minMaxColEndVis() + col_gap;
    }

    fn outlierEndVis(self: TableLayout) usize {
        return self.outlierStartVis() + @max("outliers".len, self.outlier_count_w + 1 + self.outlier_share_w);
    }

    fn outlierCountEndVis(self: TableLayout) usize {
        return self.outlierEndVis() - self.outlier_share_w - 1;
    }

    fn changeEndVis(self: TableLayout) usize {
        return self.outlierEndVis() + col_gap + self.change_w;
    }

    fn rangeStartVis(self: TableLayout) usize {
        return self.changeEndVis() + col_gap;
    }

    fn rangeHeadingVis(self: TableLayout) usize {
        return self.rangeStartVis() + (self.range_low_w -| ("95% range".len / 2 - 1));
    }

    fn padVis(w: *Io.Writer, vis: *usize, target: usize) !void {
        if (target > vis.*) {
            try w.splatByteAll(' ', target - vis.*);
            vis.* = target;
        }
    }

    fn gap(w: *Io.Writer, vis: *usize) !void {
        try padVis(w, vis, vis.* + col_gap);
    }

    fn printStyledLabel(w: *Io.Writer, t: Io.Terminal, label: []const u8, colors: []const Io.Terminal.Color) !void {
        for (colors) |c| try t.setColor(c);
        try w.writeAll(label);
        try t.setColor(.reset);
    }

    fn printHeader(w: *Io.Writer, t: Io.Terminal, layout: TableLayout, with_change: bool) !void {
        var vis: usize = 0;
        try w.splatByteAll(' ', row_indent);
        try w.writeAll("measurement");
        vis = row_indent + "measurement".len;
        try padVis(w, &vis, layout.name_w);

        try gap(w, &vis);
        try padVis(w, &vis, layout.meanSepVis() - "mean".len);
        try printStyledLabel(w, t, "mean", &.{.bright_green});
        vis = layout.meanSepVis();
        try t.setColor(.bold);
        try w.writeAll(sep_mean);
        try t.setColor(.reset);
        vis += visibleLen(sep_mean);
        try printStyledLabel(w, t, "σ", &.{.green});
        vis += visibleLen("σ");
        try padVis(w, &vis, layout.stdColEndVis());

        try gap(w, &vis);
        try padVis(w, &vis, layout.minSepVis() - "min".len);
        try printStyledLabel(w, t, "min", &.{ .bold, .cyan });
        vis = layout.minSepVis();
        try t.setColor(.bold);
        try w.writeAll(sep_minmax);
        try t.setColor(.reset);
        try printStyledLabel(w, t, "max", &.{.magenta});
        vis = layout.minSepVis() + visibleLen(sep_minmax) + "max".len;
        try padVis(w, &vis, layout.minMaxColEndVis());

        try gap(w, &vis);
        try padVis(w, &vis, layout.outlierEndVis() - "outliers".len);
        try printStyledLabel(w, t, "outliers", &.{ .bold, .bright_yellow });
        vis = layout.outlierEndVis();

        if (with_change) {
            try padVis(w, &vis, layout.changeEndVis() - "change".len);
            try printStyledLabel(w, t, "change", &.{.bold});
            vis = layout.changeEndVis();
            try padVis(w, &vis, layout.rangeHeadingVis());
            try printStyledLabel(w, t, "95% range", &.{.bold});
        }
        try w.writeAll("\n");
    }
};

fn visibleLen(s: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8CodepointSequenceLength(s[i]) catch 1;
        n += 1;
        i += len;
    }
    return n;
}

const plain_unit_suffix = "";
const UnitScaled = struct {
    val: f64,
    suffix: []const u8,
};

const ScaleThreshold = struct {
    min: f64,
    div: f64,
    ns_suffix: []const u8 = "",
    count_suffix: []const u8 = "",
    byte_suffix: []const u8 = "",
};

fn unitScaleMin(div: f64) f64 {
    return div - div / 2000.0;
}

const ns_unit_thresholds = [_]ScaleThreshold{
    .{ .min = unitScaleMin(3600.0 * 1_000_000_000), .div = 3600.0 * 1_000_000_000, .ns_suffix = "h" },
    .{ .min = unitScaleMin(60.0 * 1_000_000_000), .div = 60.0 * 1_000_000_000, .ns_suffix = "m" },
    .{ .min = unitScaleMin(1_000_000_000.0), .div = 1_000_000_000.0, .ns_suffix = "s" },
    .{ .min = unitScaleMin(1_000_000.0), .div = 1_000_000.0, .ns_suffix = "ms" },
    .{ .min = unitScaleMin(1_000.0), .div = 1_000.0, .ns_suffix = "µs" },
};

const qty_unit_thresholds = [_]ScaleThreshold{
    .{ .min = unitScaleMin(1_000_000_000_000.0), .div = 1_000_000_000_000.0, .count_suffix = "T", .byte_suffix = "TB" },
    .{ .min = unitScaleMin(1_000_000_000.0), .div = 1_000_000_000.0, .count_suffix = "G", .byte_suffix = "GB" },
    .{ .min = unitScaleMin(1_000_000.0), .div = 1_000_000.0, .count_suffix = "M", .byte_suffix = "MB" },
    .{ .min = unitScaleMin(1_000.0), .div = 1_000.0, .count_suffix = "K", .byte_suffix = "KB" },
};

fn scaleUnit(x: f64, unit: Measurement.Unit) UnitScaled {
    if (!std.math.isFinite(x)) return .{ .val = x, .suffix = plain_unit_suffix };
    if (unit == .nanoseconds) {
        for (ns_unit_thresholds) |t| {
            if (x >= t.min) return .{ .val = x / t.div, .suffix = t.ns_suffix };
        }
        return .{ .val = x, .suffix = "ns" };
    }
    for (qty_unit_thresholds) |t| {
        if (x >= t.min) return .{
            .val = x / t.div,
            .suffix = switch (unit) {
                .count => t.count_suffix,
                .bytes => t.byte_suffix,
                .nanoseconds => unreachable,
            },
        };
    }
    return .{
        .val = x,
        .suffix = plain_unit_suffix,
    };
}

fn measureScaledValueVis(buf: *[32]u8, value: f64) usize {
    var fbs = std.Io.Writer.fixed(buf);
    printNum3SigFigs(&fbs, value) catch return 0;
    return visibleLen(fbs.buffered());
}

fn measureUnit(buf: *[32]u8, x: f64, unit: Measurement.Unit) usize {
    const s = scaleUnit(x, unit);
    return measureScaledValueVis(buf, s.val) + visibleLen(s.suffix);
}

const MeasurementFieldMeta = struct {
    unit: Measurement.Unit,
    row: enum { always, unless_all_zero, never } = .always,

    fn hasRow(self: MeasurementFieldMeta, show_major_faults: bool) bool {
        return switch (self.row) {
            .always => true,
            .unless_all_zero => show_major_faults,
            .never => false,
        };
    }
};

fn measurementFieldMeta(comptime field_name: []const u8) MeasurementFieldMeta {
    if (comptime std.mem.eql(u8, field_name, "wall_time"))
        return .{ .unit = .nanoseconds };
    if (comptime std.mem.eql(u8, field_name, "peak_rss"))
        return .{ .unit = .bytes };
    if (comptime std.mem.eql(u8, field_name, "major_faults"))
        return .{ .unit = .count, .row = .unless_all_zero };
    if (comptime std.mem.eql(u8, field_name, "cpu_time"))
        return .{ .unit = .nanoseconds, .row = .never };
    return .{ .unit = .count };
}

fn rowOf(m: Command.Measurements, comptime field: []const u8, show_major_faults: bool) ?Measurement {
    return if (measurementFieldMeta(field).hasRow(show_major_faults)) @field(m, field) else null;
}

fn shownSpread(m: Measurement) f64 {
    return if (m.sample_count < 2) std.math.nan(f64) else m.std_dev;
}

fn outlierShareText(buf: *[32]u8, m: Measurement) []const u8 {
    return std.fmt.bufPrint(buf, "({d:.0}%)", .{m.outlierPercent()}) catch "(n/a)";
}

// --- Resource usage ---

const SampleResourceUsage = struct {
    cpu_time: u64,
    peak_rss: u64,
    minor_faults: u64,
    major_faults: u64,
};

const X86KernelTimeval = extern struct {
    sec: i32,
    usec: i32,
};

const X86KernelRusage = extern struct {
    utime: X86KernelTimeval,
    stime: X86KernelTimeval,
    maxrss: i32,
    ixrss: i32,
    idrss: i32,
    isrss: i32,
    minflt: i32,
    majflt: i32,
    nswap: i32,
    inblock: i32,
    oublock: i32,
    msgsnd: i32,
    msgrcv: i32,
    nsignals: i32,
    nvcsw: i32,
    nivcsw: i32,
};

comptime {
    if (@sizeOf(X86KernelRusage) != 72 or
        @offsetOf(X86KernelRusage, "maxrss") != 16 or
        @offsetOf(X86KernelRusage, "minflt") != 32)
    {
        @compileError("unexpected i386 kernel rusage layout");
    }
}

fn sampleResourceUsage(rus: process.Child.ResourceUsageStatistics) error{MissingResourceUsage}!SampleResourceUsage {
    const ru = rus.rusage orelse return error.MissingResourceUsage;
    if (builtin.cpu.arch == .x86) {
        const x86_ru: *const X86KernelRusage = @ptrCast(&ru);
        const peak_rss_kib: u64 = @intCast(@max(x86_ru.maxrss, 0));
        return .{
            .cpu_time = nanosecondsOf(x86_ru.utime) + nanosecondsOf(x86_ru.stime),
            .peak_rss = peak_rss_kib * 1024,
            .minor_faults = @intCast(@max(x86_ru.minflt, 0)),
            .major_faults = @intCast(@max(x86_ru.majflt, 0)),
        };
    }
    return .{
        .cpu_time = nanosecondsOf(ru.utime) + nanosecondsOf(ru.stime),
        .peak_rss = @intCast(rus.getMaxRss().?),
        .minor_faults = @intCast(@max(ru.minflt, 0)),
        .major_faults = @intCast(@max(ru.majflt, 0)),
    };
}

fn nanosecondsOf(time: anytype) u64 {
    const seconds: u64 = @intCast(@max(time.sec, 0));
    const microseconds: u64 = @intCast(@max(time.usec, 0));
    return seconds * std.time.ns_per_s + microseconds * std.time.ns_per_us;
}

// --- Comparison cells ---

const ChangeCell = union(enum) {
    first: enum { zero, unavailable },
    later: ?Change,

    fn of(
        m: Measurement,
        changes: ?Command.Changes,
        comptime field: []const u8,
        all_commands_have_two_samples: bool,
    ) ChangeCell {
        if (changes) |list| return .{
            .later = if (all_commands_have_two_samples) @field(list, field) else null,
        };
        const comparable = all_commands_have_two_samples and m.max > 0;
        return .{ .first = if (comparable) .zero else .unavailable };
    }

    fn isClear(self: ChangeCell) bool {
        return switch (self) {
            .first => false,
            .later => |change| if (change) |c| c.isClear() else false,
        };
    }

    fn changeText(self: ChangeCell, buf: *[64]u8) []const u8 {
        return switch (self) {
            .first => |state| if (state == .zero) "0%" else "n/a",
            .later => |change| if (change) |c| percentText(buf, c.center) else "n/a",
        };
    }

    fn range(self: ChangeCell) ?Change.Range {
        return switch (self) {
            .first => null,
            .later => |change| if (change) |c| c.range else null,
        };
    }

    fn lacksOnlyRange(self: ChangeCell) bool {
        return switch (self) {
            .first => false,
            .later => |change| change != null and change.?.range == null,
        };
    }
};

fn percentText(buf: *[64]u8, fraction: f64) []const u8 {
    const percent = @abs(fraction) * 100;
    if (percent < 0.05) return "0%";
    if (percent >= 999.5e12) return ">999T%";
    var w = Io.Writer.fixed(buf);
    writePercent(&w, if (fraction > 0) '+' else '-', percent) catch return "n/a";
    return w.buffered();
}

fn writePercent(w: *Io.Writer, sign: u8, percent: f64) !void {
    try w.writeByte(sign);
    if (percent < 999.95) return w.print("{d:.1}%", .{percent});
    if (percent < 9999.5) return w.print("{d:.0}%", .{percent});
    const scaled = scaleUnit(percent, .count);
    try printNum3SigFigs(w, scaled.val);
    try w.print("{s}%", .{scaled.suffix});
}

const UnitAlign = enum { left, right };

fn printScaledUnit(
    terminal: Io.Terminal,
    w: *Io.Writer,
    s: UnitScaled,
    color: Io.Terminal.Color,
    color_enabled: bool,
) !void {
    try terminal.setColor(color);
    try printNum3SigFigs(w, s.val);
    if (color_enabled) try terminal.setColor(.dim);
    try w.writeAll(s.suffix);
    try terminal.setColor(.reset);
}

fn writeUnitAligned(
    terminal: Io.Terminal,
    w: *Io.Writer,
    vis: *usize,
    align_side: UnitAlign,
    end_vis: usize,
    x: f64,
    unit: Measurement.Unit,
    color: Io.Terminal.Color,
    color_enabled: bool,
    buf: *[32]u8,
) !void {
    const s = scaleUnit(x, unit);
    const value_vis = measureScaledValueVis(buf, s.val);
    const suffix_vis = visibleLen(s.suffix);
    switch (align_side) {
        .right => {
            try TableLayout.padVis(w, vis, end_vis - value_vis - suffix_vis);
            try printScaledUnit(terminal, w, s, color, color_enabled);
            vis.* = end_vis;
        },
        .left => {
            try printScaledUnit(terminal, w, s, color, color_enabled);
            vis.* += value_vis + suffix_vis;
        },
    }
}

fn writeChange(
    w: *Io.Writer,
    terminal: Io.Terminal,
    vis: *usize,
    layout: TableLayout,
    cell: ChangeCell,
) !void {
    var buf: [64]u8 = undefined;
    const change = cell.changeText(&buf);
    try TableLayout.padVis(w, vis, layout.changeEndVis() - visibleLen(change));
    try terminal.setColor(if (cell.isClear()) .bold else .dim);
    try w.writeAll(change);
    try terminal.setColor(.reset);
    vis.* += visibleLen(change);
    if (cell.range()) |range| {
        const low = percentText(&buf, range.low);
        try TableLayout.padVis(w, vis, layout.rangeStartVis() + layout.range_low_w - visibleLen(low));
        try terminal.setColor(.dim);
        try w.writeAll(low);
        try w.writeAll(sep_minmax);
        try w.writeAll(percentText(&buf, range.high));
        try terminal.setColor(.reset);
    } else if (cell.lacksOnlyRange()) {
        try TableLayout.padVis(w, vis, layout.rangeStartVis());
        try terminal.setColor(.dim);
        try w.writeAll("n/a");
        try terminal.setColor(.reset);
    }
}

// --- Options and limits ---

fn jsonPathFromEqualsArg(arg: []const u8) ?[]const u8 {
    const prefix = "--json=";
    if (!std.mem.startsWith(u8, arg, prefix)) return null;
    const path = arg[prefix.len..];
    if (path.len == 0) return default_json_output_path;
    return path;
}

fn exitRequiresNumber(arg: []const u8) noreturn {
    std.debug.print("'{s}' requires a number.\n{s}", .{ arg, help.short_usage });
    process.exit(1);
}

fn parseFlagInt(
    comptime int_type: type,
    args: []const []const u8,
    arg_i: *usize,
    flag: []const u8,
) int_type {
    arg_i.* += 1;
    if (arg_i.* >= args.len) exitRequiresNumber(flag);
    return std.fmt.parseInt(int_type, args[arg_i.*], 10) catch exitRequiresNumber(flag);
}

fn durationNsFromMs(duration_ms: u64) error{DurationTooLarge}!u64 {
    return std.math.mul(u64, duration_ms, std.time.ns_per_ms) catch error.DurationTooLarge;
}

fn groupDurationNsFromMs(
    duration_ms: u64,
    command_count: usize,
) error{DurationTooLarge}!u64 {
    const per_command_ns = try durationNsFromMs(duration_ms);
    const count = std.math.cast(u64, command_count) orelse return error.DurationTooLarge;
    return std.math.mul(u64, per_command_ns, count) catch error.DurationTooLarge;
}

fn maximumDurationMs(command_count: usize) u64 {
    const count = std.math.cast(u64, command_count) orelse return 0;
    return std.math.maxInt(u64) / std.time.ns_per_ms / count;
}

fn defaultMinSamples(max_samples: u64) u64 {
    return std.math.clamp(max_samples, 1, default_min_samples);
}

const RunInputError = help.SampleLimitsError || error{
    MissingCommand,
    DurationTooLarge,
};

fn validateRunInput(
    command_count: usize,
    min_samples: u64,
    max_samples: u64,
    duration_ms: u64,
) RunInputError!u64 {
    if (command_count == 0) return error.MissingCommand;
    try help.validateSampleLimits(min_samples, max_samples);
    return groupDurationNsFromMs(duration_ms, command_count);
}

fn exitSampleLimitError(err: help.SampleLimitsError) noreturn {
    std.debug.print("error: {s}\n", .{help.errorMessage(err)});
    process.exit(1);
}

// --- Results table ---

fn printCommandResults(
    stdout_w: *Io.Writer,
    terminal: ?Io.Terminal,
    commands: []const Command,
) !void {
    const t = terminal orelse return;
    const show_major_faults = anyCommandHasMajorFaults(commands);
    var all_commands_have_two_samples = true;
    for (commands) |command| {
        if (command.sample_count < 2) {
            all_commands_have_two_samples = false;
            break;
        }
    }
    const layout = TableLayout.computeReport(
        commands,
        show_major_faults,
        all_commands_have_two_samples,
    );
    const with_change = commands.len >= 2;
    for (commands, 1..) |command, command_n| {
        const run_noun = if (command.sample_count == 1) "run" else "runs";
        try t.setColor(.bold);
        try stdout_w.print("Benchmark {d}", .{command_n});
        try t.setColor(.dim);
        if (command.failed_sample_count > 0) {
            try stdout_w.print(" ({d} {s}, {d} failed)", .{
                command.sample_count,
                run_noun,
                command.failed_sample_count,
            });
        } else {
            try stdout_w.print(" ({d} {s})", .{ command.sample_count, run_noun });
        }
        try t.setColor(.reset);
        try stdout_w.print(": {s}\n", .{command.raw_cmd});

        try printResultsTable(
            stdout_w,
            t,
            layout,
            command.measurements,
            command.changes,
            with_change,
            show_major_faults,
            all_commands_have_two_samples,
        );

        try stdout_w.flush();
    }
}

fn printResultsTable(
    w: *Io.Writer,
    terminal: Io.Terminal,
    layout: TableLayout,
    measurements: Command.Measurements,
    changes: ?Command.Changes,
    with_change: bool,
    show_major_faults: bool,
    all_commands_have_two_samples: bool,
) !void {
    try TableLayout.printHeader(w, terminal, layout, with_change);
    inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
        if (rowOf(measurements, field, show_major_faults)) |m| {
            const cell: ?ChangeCell = if (with_change)
                .of(m, changes, field, all_commands_have_two_samples)
            else
                null;
            try printMeasurement(terminal, layout, m, field, cell);
        }
    }
}

fn summarizeSamples(samples: []const Sample, values: []u64, counters: Counters) Command.Measurements {
    var out: Command.Measurements = undefined;
    inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
        for (samples, values[0..samples.len]) |sample, *value| value.* = @field(sample, field);
        const summary = stats.summarize(values[0..samples.len], measurementFieldMeta(field).unit);
        if (comptime counterIndex(field)) |i| {
            @field(out, field) = if (counters.isSet(i)) summary else null;
        } else @field(out, field) = summary;
    }
    return out;
}

fn changesByRound(first: []const Sample, later: []const Sample, log_ratios: []f64) Command.Changes {
    var changes: Command.Changes = .{};
    if (first.len < 2) return changes;
    inline for (comptime std.meta.fieldNames(Command.Changes)) |field| {
        const complete = for (first, later, log_ratios) |a, b, *log_ratio| {
            log_ratio.* = stats.logRatio(@field(a, field), @field(b, field)) orelse break false;
        } else true;
        if (complete) @field(changes, field) = stats.changeFromLogRatios(log_ratios);
    }
    return changes;
}

fn anyCommandHasMajorFaults(commands: []const Command) bool {
    for (commands) |command| {
        if (command.measurements.major_faults.max > 0) return true;
    }
    return false;
}

fn parseCommand(arena: std.mem.Allocator, raw_cmd: []const u8, search_path: []const u8) !Command {
    var cmd_argv: std.ArrayList([]const u8) = .empty;
    argv_parse.parseCommandLine(arena, &cmd_argv, raw_cmd) catch |err| {
        std.debug.print("could not parse command '{s}': {s}\n", .{
            raw_cmd,
            argv_parse.errorMessage(err),
        });
        process.exit(1);
    };
    const argv = try cmd_argv.toOwnedSlice(arena);
    return .{
        .raw_cmd = raw_cmd,
        .argv = argv,
        .program = try .prepare(arena, argv, search_path),
        .measurements = undefined,
        .sample_count = 0,
        .failed_sample_count = 0,
    };
}

// --- Run notes ---

const outlier_note_min_metrics: u32 = 2;

fn measurementsTriggerOutlierNote(m: Command.Measurements) bool {
    var count: u32 = 0;
    inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
        const row = rowOf(m, field, true);
        if (row != null and row.?.hasManyOutliers()) {
            count += 1;
            if (count >= outlier_note_min_metrics) return true;
        }
    }
    return false;
}

fn anyCommandTriggersOutlierNote(commands: []const Command) bool {
    for (commands) |cmd| {
        if (measurementsTriggerOutlierNote(cmd.measurements)) return true;
    }
    return false;
}

fn everyCommandHasOneSample(commands: []const Command) bool {
    for (commands) |command| {
        if (command.sample_count != 1) return false;
    }
    return commands.len > 0;
}

// --- Command order ---

const CommandBenchmarkConfig = struct {
    min_samples: u64,
    max_samples: u64,
    group_budget_ns: u64,
    allow_failures: bool,
    warmup: usize,
    launcher: *launch.Launcher,
    child_exit_notifier: ?*ChildExitNotifier,
    preparation: ?*Preparation,
    counters: Counters,
};

const Preparation = struct {
    command: Command,
    launcher: launch.Launcher,
};

const CommandRoundOrder = struct {
    command_count: usize,
    cycle_index: u128,
    rotation: usize,
    zero_raw_position: usize,

    fn measured(command_count: usize, round_index: u64) CommandRoundOrder {
        return initAt(command_count, round_index);
    }

    fn beforeFirstMeasured(command_count: usize, rounds_before: usize) CommandRoundOrder {
        std.debug.assert(rounds_before > 0);
        const count: u128 = command_count;
        const distance: u128 = rounds_before;
        const rotation_back = distance % count;
        const rotation: usize = if (rotation_back == 0)
            0
        else
            @intCast(count - rotation_back);
        const blocks_back = (distance - 1) / count + 1;
        const cycle_count = commandOrderCycleCount(command_count);
        const cycle_back = blocks_back % cycle_count;
        const cycle_index = if (cycle_back == 0) 0 else cycle_count - cycle_back;
        return init(command_count, cycle_index, rotation);
    }

    fn initAt(command_count: usize, round_index: u128) CommandRoundOrder {
        const count: u128 = command_count;
        return init(
            command_count,
            round_index / count % commandOrderCycleCount(command_count),
            @intCast(round_index % count),
        );
    }

    fn init(
        command_count: usize,
        cycle_index: u128,
        rotation: usize,
    ) CommandRoundOrder {
        var order = CommandRoundOrder{
            .command_count = command_count,
            .cycle_index = cycle_index,
            .rotation = rotation,
            .zero_raw_position = 0,
        };
        if (command_count <= 4) return order;
        while (order.rawGenericVertex(order.zero_raw_position) != 0) {
            order.zero_raw_position += 1;
            std.debug.assert(order.zero_raw_position < command_count);
        }
        return order;
    }

    fn commandAt(self: CommandRoundOrder, position: usize) usize {
        std.debug.assert(position < self.command_count);
        return switch (self.command_count) {
            1 => 0,
            2 => blk: {
                const base = [2]usize{ 0, 1 };
                break :blk (base[position] + self.rotation) % 2;
            },
            3 => blk: {
                const bases = [2][3]usize{
                    .{ 0, 1, 2 },
                    .{ 0, 2, 1 },
                };
                const base = bases[@intCast(self.cycle_index)];
                const shift = self.rotation * base[2];
                break :blk (base[position] + shift) % 3;
            },
            4 => blk: {
                const bases = [4][4]usize{
                    .{ 0, 1, 2, 3 },
                    .{ 0, 2, 1, 3 },
                    .{ 0, 2, 3, 1 },
                    .{ 0, 3, 2, 1 },
                };
                const base = bases[@intCast(self.cycle_index)];
                const shift = self.rotation * base[3];
                break :blk (base[position] + shift) % 4;
            },
            else => self.genericCommandAt(position),
        };
    }

    fn positionOf(self: CommandRoundOrder, command_index: usize) usize {
        for (0..self.command_count) |position| {
            if (self.commandAt(position) == command_index) return position;
        }
        unreachable;
    }

    fn genericCommandAt(self: CommandRoundOrder, position: usize) usize {
        const base_position = subtractModulo(position, self.rotation, self.command_count);
        const reverse = self.cycle_index % 2 == 1;
        const raw_position = if (reverse)
            subtractModulo(self.zero_raw_position, base_position, self.command_count)
        else
            addModulo(self.zero_raw_position, base_position, self.command_count);
        return self.rawGenericVertex(raw_position);
    }

    fn rawGenericVertex(self: CommandRoundOrder, raw_position: usize) usize {
        const n = self.command_count;
        if (n % 2 == 1) {
            if (raw_position == 0) return n - 1;
            const path_index: usize = @intCast(self.cycle_index / 2);
            return alternatingPathVertex(n - 1, path_index, raw_position - 1);
        }

        const within_matching: usize = @intCast(self.cycle_index % n);
        const path_index = within_matching / 2;
        const matching_index: usize = @intCast(self.cycle_index / n);
        return mapAlternatingPathToPairing(
            n,
            matching_index,
            alternatingPathVertex(n, path_index, raw_position),
        );
    }
};

fn commandOrderCycleCount(command_count: usize) u128 {
    return switch (command_count) {
        1, 2 => 1,
        3 => 2,
        4 => 4,
        else => if (command_count % 2 == 1)
            @as(u128, command_count - 1)
        else
            @as(u128, command_count) * @as(u128, command_count - 1),
    };
}

fn addModulo(a: usize, b: usize, modulus: usize) usize {
    std.debug.assert(a < modulus and b < modulus);
    return if (a >= modulus - b) a - (modulus - b) else a + b;
}

fn subtractModulo(a: usize, b: usize, modulus: usize) usize {
    std.debug.assert(a < modulus and b < modulus);
    return if (a >= b) a - b else modulus - (b - a);
}

fn alternatingPathVertex(order: usize, path_index: usize, position: usize) usize {
    std.debug.assert(order % 2 == 0);
    std.debug.assert(path_index < order / 2);
    std.debug.assert(position < order);
    if (position == 0) return path_index;
    const distance = (position + 1) / 2;
    return if (position % 2 == 1)
        subtractModulo(path_index, distance, order)
    else
        addModulo(path_index, distance, order);
}

fn mapAlternatingPathToPairing(
    command_count: usize,
    matching_index: usize,
    vertex: usize,
) usize {
    const half = command_count / 2;
    const circle_count = command_count - 1;
    const pair_index = vertex % half;
    if (vertex < half) {
        if (pair_index == 0) return command_count - 1;
        return subtractModulo(matching_index, pair_index, circle_count);
    }
    if (pair_index == 0) return matching_index;
    return addModulo(matching_index, pair_index, circle_count);
}

// --- Sampling ---

const PerfFdReadError = std.posix.ReadError || error{ShortPerfRead};

const PerfReadFailure = struct {
    counter_index: usize,
    reason: union(enum) {
        read: PerfFdReadError,
        schedule: struct {
            time_enabled: u64,
            time_running: u64,
        },
    },
};

const SampleMeasurementFailure = union(enum) {
    perf_disable: PerfSampleDisableError,
    perf_read: PerfReadFailure,
    missing_resource_usage,
};

const SampleMeasurementResult = union(enum) {
    sample: Sample,
    failure: SampleMeasurementFailure,
};

const MeasuredSample = struct {
    measurement: SampleMeasurementResult,
    term: process.Child.Term,
};

const TargetWaitResult = struct {
    term: process.Child.Term,
    duration: Io.Duration,
};

const MeasuredSampleDecision = enum {
    accepted,
    accepted_failure,
    rejected_exit,
    rejected_termination,
    measurement_failed,
};

fn decideMeasuredSample(
    term: process.Child.Term,
    allow_failures: bool,
    measurement: SampleMeasurementResult,
) MeasuredSampleDecision {
    switch (term) {
        .exited => |code| {
            if (code != 0 and !allow_failures) return .rejected_exit;
        },
        else => return .rejected_termination,
    }
    switch (measurement) {
        .failure => return .measurement_failed,
        .sample => {},
    }
    return switch (term) {
        .exited => |code| if (code == 0) .accepted else .accepted_failure,
        else => unreachable,
    };
}

fn finishSampleMeasurement(
    duration: Io.Duration,
    usage: process.Child.ResourceUsageStatistics,
    perf_fds: *const [perf_measurements.len]fd_t,
    counters: Counters,
) SampleMeasurementResult {
    if (counters.findFirstSet()) |leader| {
        disablePerfGroupAfterSample(perf_fds[leader]) catch |err| {
            return .{ .failure = .{ .perf_disable = err } };
        };
    }

    const perf_result = readSamplePerfCounters(perf_fds, counters);
    const perf_values = switch (perf_result) {
        .values => |values| values,
        .failure => |failure| return .{ .failure = .{ .perf_read = failure } },
    };

    const resource_usage = sampleResourceUsage(usage) catch {
        return .{ .failure = .missing_resource_usage };
    };
    var sample: Sample = .{
        .wall_time = @intCast(duration.toNanoseconds()),
        .cpu_time = resource_usage.cpu_time,
        .peak_rss = resource_usage.peak_rss,
        .minor_faults = resource_usage.minor_faults,
        .major_faults = resource_usage.major_faults,
        .cpu_cycles = undefined,
        .instructions = undefined,
        .cache_references = undefined,
        .cache_misses = undefined,
        .branch_misses = undefined,
    };
    inline for (perf_measurements, perf_values) |measurement, value| @field(sample, measurement.name) = value;
    return .{ .sample = sample };
}

fn runMeasuredSample(
    io: Io,
    launcher: *launch.Launcher,
    command: *const Command,
    stderr_capture: ?*StderrCaptureBuf,
    child_exit_notifier: ?*ChildExitNotifier,
    counters: Counters,
    bar: ?*progress.ProgressBar,
) !MeasuredSample {
    var perf_fds: [perf_measurements.len]fd_t = @splat(-1);
    try openPerfGroup(io, &perf_fds, counters);
    defer closePerfFds(&perf_fds);

    if (counters.findFirstSet()) |leader| try resetPerfGroupBeforeSample(perf_fds[leader]);

    if (stderr_capture) |capture_buf| capture_buf.reset();
    if (child_exit_notifier) |notifier|
        notifier.prepare() catch return error.TargetWaitFailed;
    const streams = launcher.openStreams(stderr_capture != null) catch |err| {
        printCannotExecute(bar, command, err);
        return error.TargetStartFailed;
    };

    const start: Io.Timestamp = .now(io, .awake);
    var child = startTarget(launcher, &command.program, streams, true) catch |err| {
        printCannotExecute(bar, command, err);
        return error.TargetStartFailed;
    };

    const waited = if (stderr_capture) |capture_buf|
        waitChildAndDrainStderr(io, &child, start, capture_buf, child_exit_notifier)
    else
        waitMeasuredChild(io, &child, start);
    const target = waited catch |err| {
        printCannotExecute(bar, command, err);
        return error.TargetWaitFailed;
    };
    if (launcher.failureOfEndedChild()) |err| {
        printCannotExecute(bar, command, err);
        return error.TargetStartFailed;
    }

    return .{
        .measurement = finishSampleMeasurement(target.duration, child.resource_usage_statistics, &perf_fds, counters),
        .term = target.term,
    };
}

fn printCannotExecute(bar: ?*progress.ProgressBar, command: *const Command, err: anyerror) void {
    if (bar) |b| b.clear() catch {};
    std.debug.print("\nerror: Couldn't execute {s}: {t}\n", .{ command.argv[0], err });
}

fn runWarmup(
    io: Io,
    launcher: *launch.Launcher,
    command: *const Command,
    stderr_capture: ?*StderrCaptureBuf,
    child_exit_notifier: ?*ChildExitNotifier,
) !process.Child.Term {
    if (stderr_capture) |capture_buf| capture_buf.reset();
    if (child_exit_notifier) |notifier|
        notifier.prepare() catch return error.TargetWaitFailed;
    const streams = try launcher.openStreams(stderr_capture != null);
    var child = try startTarget(launcher, &command.program, streams, false);
    const term = if (stderr_capture) |capture_buf|
        (try waitChildAndDrainStderr(io, &child, .now(io, .awake), capture_buf, child_exit_notifier)).term
    else
        (try waitChild(io, &child)).term;
    if (launcher.failureOfEndedChild()) |err| return err;
    return term;
}

fn prepareRun(
    io: Io,
    config: CommandBenchmarkConfig,
    commands: []const Command,
    bar: ?*progress.ProgressBar,
    stderr_w: *Io.Writer,
) !void {
    const preparation = config.preparation orelse return;
    const command = &preparation.command;
    if (runWarmup(io, &preparation.launcher, command, null, null)) |term| {
        if (term == .exited and term.exited == 0) return;
        if (bar) |b| b.clear() catch {};
        switch (term) {
            .exited => |code| std.debug.print("\nerror: --prepare '{s}' failed with exit code {d}\n", .{ command.raw_cmd, code }),
            .signal => |signal| std.debug.print("\nerror: --prepare '{s}' terminated by signal {d}\n", .{ command.raw_cmd, @intFromEnum(signal) }),
            .stopped, .unknown => std.debug.print("\nerror: --prepare '{s}' ended abnormally\n", .{command.raw_cmd}),
        }
        std.debug.print("hint: run it by itself to see why\n", .{});
    } else |err| printCannotExecute(bar, command, err);
    printCollectionNotesOnStop(stderr_w, commands);
    return error.CliReported;
}

fn runOneWarmup(
    io: Io,
    command: *Command,
    config: CommandBenchmarkConfig,
    commands: []const Command,
    stderr_w: *Io.Writer,
) !void {
    try prepareRun(io, config, commands, null, stderr_w);
    const stderr_capture: ?*StderrCaptureBuf = if (config.allow_failures)
        &command.stderr_capture.?
    else
        null;
    const term = runWarmup(
        io,
        config.launcher,
        command,
        stderr_capture,
        config.child_exit_notifier,
    ) catch |err| {
        printCannotExecute(null, command, err);
        printCollectionNotesOnStop(stderr_w, commands);
        return error.CliReported;
    };
    switch (term) {
        .exited => |code| {
            if (code != 0 and !config.allow_failures) {
                std.debug.print("\nerror: warmup for '{s}' failed with exit code {d}\n", .{ command.raw_cmd, code });
                std.debug.print("hint: pass --allow-failures to capture stderr from failing runs\n", .{});
                printCollectionNotesOnStop(stderr_w, commands);
                return error.CliReported;
            }
        },
        .signal => |signal| {
            std.debug.print("\nerror: warmup for '{s}' terminated by signal {d}\n", .{ command.raw_cmd, @intFromEnum(signal) });
            printCollectionNotesOnStop(stderr_w, commands);
            return error.CliReported;
        },
        .stopped, .unknown => {
            std.debug.print("\nerror: warmup for '{s}' ended abnormally\n", .{command.raw_cmd});
            printCollectionNotesOnStop(stderr_w, commands);
            return error.CliReported;
        },
    }
}

fn collectOneMeasuredSample(
    io: Io,
    command: *Command,
    command_n: usize,
    commands: []const Command,
    config: CommandBenchmarkConfig,
    bar: ?*progress.ProgressBar,
    stderr_w: *Io.Writer,
) !void {
    try prepareRun(io, config, commands, bar, stderr_w);
    const perf_ioctl_skip_limit = perfIoctlSkipLimit(config.max_samples);
    const measured = measured: while (true) {
        const stderr_capture: ?*StderrCaptureBuf = if (config.allow_failures)
            &command.stderr_capture.?
        else
            null;
        const measured = runMeasuredSample(
            io,
            config.launcher,
            command,
            stderr_capture,
            config.child_exit_notifier,
            config.counters,
            bar,
        ) catch |err| switch (err) {
            error.BadLeaderFd, error.DisableBeforeSpawnFailed, error.ResetFailed => {
                const setup_error: PerfSampleResetError = switch (err) {
                    error.BadLeaderFd => error.BadLeaderFd,
                    error.DisableBeforeSpawnFailed => error.DisableBeforeSpawnFailed,
                    error.ResetFailed => error.ResetFailed,
                    else => unreachable,
                };
                if (command.perf_setup_first_error == null) {
                    command.perf_setup_first_error = setup_error;
                }
                command.perf_setup_skip_count += 1;
                if (command.perf_setup_skip_count >= perf_ioctl_skip_limit) {
                    if (bar) |b| b.clear() catch {};
                    std.debug.print(
                        "\nerror: perf setup failed {d} times for '{s}': {s}\n",
                        .{
                            command.perf_setup_skip_count,
                            command.raw_cmd,
                            perfSetupFailureDetail(command.perf_setup_first_error.?),
                        },
                    );
                    printCollectionNotesOnStopExceptPerf(
                        stderr_w,
                        commands,
                        command_n - 1,
                    );
                    return error.CliReported;
                }
                continue;
            },
            error.PerfOpenFailed,
            error.TargetStartFailed,
            error.TargetWaitFailed,
            => {
                printCollectionNotesOnStop(stderr_w, commands);
                return error.CliReported;
            },
        };
        break :measured measured;
    };

    switch (decideMeasuredSample(measured.term, config.allow_failures, measured.measurement)) {
        .rejected_exit => {
            if (bar) |b| b.clear() catch {};
            std.debug.print("\nerror: Benchmark {d} command '{s}' failed with exit code {d}\n", .{
                command_n,
                command.raw_cmd,
                measured.term.exited,
            });
            std.debug.print("hint: pass --allow-failures to capture stderr from failing runs\n", .{});
            printCollectionNotesOnStop(stderr_w, commands);
            return error.CliReported;
        },
        .rejected_termination => {
            if (bar) |b| b.clear() catch {};
            switch (measured.term) {
                .signal => |signal| std.debug.print(
                    "\nerror: Benchmark {d} command '{s}' terminated by signal {d}\n",
                    .{ command_n, command.raw_cmd, @intFromEnum(signal) },
                ),
                .stopped => |signal| std.debug.print(
                    "\nerror: Benchmark {d} command '{s}' stopped by signal {d}\n",
                    .{ command_n, command.raw_cmd, @intFromEnum(signal) },
                ),
                .unknown => |status| std.debug.print(
                    "\nerror: Benchmark {d} command '{s}' returned unknown wait status {d}\n",
                    .{ command_n, command.raw_cmd, status },
                ),
                .exited => unreachable,
            }
            printCollectionNotesOnStop(stderr_w, commands);
            return error.CliReported;
        },
        .measurement_failed => {
            if (bar) |b| b.clear() catch {};
            printSampleMeasurementFailure(measured.measurement.failure);
            printCollectionNotesOnStop(stderr_w, commands);
            return error.CliReported;
        },
        .accepted_failure => {
            const code = measured.term.exited;
            command.failed_sample_count += 1;
            if (command.first_failure_sample == null) {
                command.first_failure_sample = command.sample_count + 1;
                command.first_failure_exit_code = code;
                command.first_failure_stderr = command.stderr_capture.?.view();
                command.stderr_capture = command.stderr_capture_spare;
                command.stderr_capture_spare = null;
            }
        },
        .accepted => {},
    }

    std.debug.assert(command.sample_count < command.samples.len);
    command.samples[command.sample_count] = measured.measurement.sample;
    command.samples[command.sample_count].exit_code = measured.term.exited;
    command.sample_count += 1;
}

fn shouldRunAnotherRound(
    completed_rounds: u64,
    min_samples: u64,
    max_samples: u64,
    elapsed_ns: u64,
    budget_ns: u64,
) bool {
    return completed_rounds < max_samples and
        (completed_rounds < min_samples or elapsed_ns < budget_ns);
}

fn updateRoundProgress(
    io: Io,
    bar: *progress.ProgressBar,
    completed_rounds: u64,
    command_count: usize,
    elapsed_ns: u64,
    config: CommandBenchmarkConfig,
) !void {
    const count: u64 = @intCast(command_count);
    var ns_per_round = elapsed_ns / completed_rounds;
    if (ns_per_round == 0) ns_per_round = 1;
    const duration_rounds = std.math.divCeil(u64, config.group_budget_ns, ns_per_round) catch unreachable;
    const estimated_rounds = @min(
        config.max_samples,
        @max(completed_rounds, duration_rounds, config.min_samples),
    );
    bar.current = completed_rounds *| count;
    bar.estimate = estimated_rounds *| count;
    try bar.render(io);
}

const StopReason = enum { duration, max_samples };

fn benchmarkCommands(
    io: Io,
    commands: []Command,
    config: CommandBenchmarkConfig,
    bar: ?*progress.ProgressBar,
    stderr_w: *Io.Writer,
) !StopReason {
    const command_count = commands.len;
    for (0..config.warmup) |warmup_round| {
        const rounds_before_measurement = config.warmup - warmup_round;
        const order = CommandRoundOrder.beforeFirstMeasured(
            command_count,
            rounds_before_measurement,
        );
        for (0..command_count) |position| {
            const command_index = order.commandAt(position);
            try runOneWarmup(
                io,
                &commands[command_index],
                config,
                commands,
                stderr_w,
            );
        }
    }

    const collection_start: Io.Timestamp = .now(io, .awake);
    var completed_rounds: u64 = 0;
    while (shouldRunAnotherRound(
        completed_rounds,
        config.min_samples,
        config.max_samples,
        @intCast(collection_start.untilNow(io, .awake).toNanoseconds()),
        config.group_budget_ns,
    )) {
        const order = CommandRoundOrder.measured(command_count, completed_rounds);
        for (0..command_count) |position| {
            const command_index = order.commandAt(position);
            try collectOneMeasuredSample(
                io,
                &commands[command_index],
                command_index + 1,
                commands,
                config,
                bar,
                stderr_w,
            );
        }
        completed_rounds += 1;
        for (commands) |command| {
            std.debug.assert(command.sample_count == completed_rounds);
        }
        if (bar) |b| {
            try updateRoundProgress(
                io,
                b,
                completed_rounds,
                command_count,
                @intCast(collection_start.untilNow(io, .awake).toNanoseconds()),
                config,
            );
        }
    }

    if (bar) |b| {
        b.estimate = b.current;
        try b.renderFinal(io);
        try b.clear();
        try stderr_w.writeAll("\n");
        try stderr_w.flush();
    }
    return if (completed_rounds == config.max_samples) .max_samples else .duration;
}

// --- JSON destination ---

fn jsonFileErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "access denied",
        error.NoSpaceLeft => "no space left on the device",
        error.DiskQuota => "the disk quota is full",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.FileNotFound => "the path or a parent directory does not exist",
        error.NotDir => "a path component is not a directory",
        error.IsDir => "the path is a directory",
        error.PathAlreadyExists => "the destination cannot be replaced",
        error.SymLinkLoop => "a path component contains a symbolic-link loop",
        error.NameTooLong => "the path is too long",
        error.BadPathName => "the path is invalid",
        error.ProcessFdQuotaExceeded => "the process has too many open files",
        error.SystemFdQuotaExceeded => "the system has too many open files",
        error.SystemResources => "the system does not have enough resources",
        error.FileBusy, error.DeviceBusy => "the destination is busy",
        error.FileSystem, error.InputOutput => "the file system rejected the operation",
        error.WouldBlock => "the destination would block",
        error.WriteFailed => "the write failed",
        else => "the file operation failed",
    };
}

fn reportJsonFileError(path: []const u8, err: anyerror) void {
    std.debug.print("\nerror: cannot write JSON to '{s}': {s}\n", .{
        path,
        jsonFileErrorMessage(err),
    });
}

fn replacesProgram(io: Io, dir: Io.Dir, path: []const u8) bool {
    const stat = dir.statFile(io, path, .{}) catch return false;
    if (stat.kind != .file or stat.permissions.toMode() & 0o111 == 0) return false;
    const file = dir.openFile(io, path, .{}) catch return true;
    defer file.close(io);
    var first: [1]u8 = undefined;
    const length = file.readStreaming(io, &.{&first}) catch return true;
    return length == 0 or first[0] != '{';
}

fn checkJsonDestination(io: Io, dir: Io.Dir, path: []const u8) !void {
    if (path.len == 0) return error.FileNotFound;
    if (path[path.len - 1] == '/') return error.IsDir;
    if (dir.statFile(io, path, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .directory) return error.IsDir;
    } else |err| if (err != error.FileNotFound) return err;
    const parent = std.fs.path.dirname(path) orelse ".";
    try dir.access(io, parent, .{ .write = true, .execute = true });
}

fn checkInput(io: Io, dir: Io.Dir, path: []const u8) !void {
    const stat = try dir.statFile(io, path, .{});
    if (stat.kind == .directory) return error.IsDir;
    if (stat.kind != .file and !std.mem.eql(u8, path, "/dev/null")) return error.NotOpenedAnew;
    try dir.access(io, path, .{ .read = true });
}

fn inputErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.NotOpenedAnew => "every run reads it from the start, so it must be a regular file",
        else => jsonFileErrorMessage(err),
    };
}

fn existingJsonFilePermissions(io: Io, path: []const u8) !?Io.File.Permissions {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return if (stat.kind == .file) stat.permissions else null;
}

// --- Command line ---

fn reportUnhandledCliError(err: anyerror) void {
    switch (err) {
        error.OutOfMemory => std.debug.print("error: zebrac does not have enough memory\n", .{}),
        error.WriteFailed => std.debug.print("error: cannot write command output\n", .{}),
        error.ReadFailed => std.debug.print("error: cannot read command input\n", .{}),
        error.Canceled => std.debug.print("error: the operation was canceled\n", .{}),
        else => std.debug.print("error: zebrac could not finish: {t}\n", .{err}),
    }
}

fn runMain(init: process.Init.Minimal) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    const args = try init.args.toSlice(arena);
    const search_path = init.environ.getPosix("PATH") orelse launch.default_search_path;

    var stdout_buffer: [stream_io_buf_len]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout_w = &stdout_writer.interface;

    var stderr_buffer: [stream_io_buf_len]u8 = undefined;
    var stderr_writer = Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const stderr_w = &stderr_writer.interface;

    var commands: std.ArrayList(Command) = .empty;
    var duration_ms = default_duration_ms;
    var color: ColorMode = .auto;
    var allow_failures = false;
    var json_path: ?[]const u8 = null;
    var input_path: ?[:0]const u8 = null;
    var prepare_command: ?Command = null;
    var quiet = false;
    var export_samples = false;
    var requested_min_samples: ?u64 = null;
    var max_samples: u64 = help.max_samples_cap;
    var max_samples_clamped_from: ?u64 = null;
    var warmup: usize = default_warmup;

    var parse_flags = true;
    var arg_i: usize = 1;
    while (arg_i < args.len) : (arg_i += 1) {
        const arg = args[arg_i];
        if (!parse_flags or !std.mem.startsWith(u8, arg, "-")) {
            try commands.append(arena, try parseCommand(arena, arg, search_path));
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            parse_flags = false;
            continue;
        }
        if (jsonPathFromEqualsArg(arg)) |path| {
            json_path = path;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout_w.writeAll(help.usage_text);
            try stdout_w.flush();
            return process.cleanExit(io);
        } else if (std.mem.eql(u8, arg, "--version")) {
            try stdout_w.writeAll(help.version_line);
            try stdout_w.flush();
            return process.cleanExit(io);
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--duration")) {
            duration_ms = parseFlagInt(u64, args, &arg_i, arg);
        } else if (std.mem.eql(u8, arg, "--input")) {
            arg_i += 1;
            if (arg_i >= args.len) {
                std.debug.print("'{s}' requires a file.\n{s}", .{ arg, help.short_usage });
                process.exit(1);
            }
            input_path = args[arg_i];
        } else if (std.mem.eql(u8, arg, "--prepare")) {
            arg_i += 1;
            if (arg_i >= args.len) {
                std.debug.print("'{s}' requires a command.\n{s}", .{ arg, help.short_usage });
                process.exit(1);
            }
            prepare_command = try parseCommand(arena, args[arg_i], search_path);
        } else if (std.mem.eql(u8, arg, "--color")) {
            arg_i += 1;
            if (arg_i >= args.len) {
                std.debug.print("'{s}' requires a mode; options are 'auto', 'never', and 'ansi'.\n{s}", .{ arg, help.short_usage });
                process.exit(1);
            }
            const next = args[arg_i];
            if (std.meta.stringToEnum(ColorMode, next)) |when| {
                color = when;
            } else {
                std.debug.print(
                    \\unable to parse --color argument '{s}'
                    \\
                    \\available options are 'auto', 'never' and 'ansi'
                    \\
                , .{next});
                process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--allow-failures")) {
            allow_failures = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            if (arg_i + 1 < args.len and !std.mem.startsWith(u8, args[arg_i + 1], "-")) {
                arg_i += 1;
                json_path = args[arg_i];
            } else {
                json_path = default_json_output_path;
            }
        } else if (std.mem.eql(u8, arg, "--samples")) {
            export_samples = true;
        } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--min-samples")) {
            requested_min_samples = parseFlagInt(u64, args, &arg_i, arg);
        } else if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--max-samples")) {
            const parsed_max = parseFlagInt(u64, args, &arg_i, arg);
            max_samples = @min(parsed_max, help.max_samples_cap);
            max_samples_clamped_from = if (parsed_max > help.max_samples_cap) parsed_max else null;
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--warmup")) {
            warmup = parseFlagInt(usize, args, &arg_i, arg);
        } else {
            std.debug.print("unrecognized argument: '{s}'\n{s}", .{ arg, help.short_usage });
            process.exit(1);
        }
    }

    if (json_path) |path| {
        if (replacesProgram(io, .cwd(), path)) {
            @branchHint(.cold);
            std.debug.print(
                \\error: --json would replace the program '{s}' with JSON
                \\hint: put -- before the commands, or name another file with --json=<path>
                \\
            , .{path});
            process.exit(1);
        }
    }

    const min_samples = requested_min_samples orelse defaultMinSamples(max_samples);
    const group_budget_ns = validateRunInput(
        commands.items.len,
        min_samples,
        max_samples,
        duration_ms,
    ) catch |err| switch (err) {
        error.MissingCommand => {
            @branchHint(.cold);
            try stdout_w.writeAll(help.usage_text);
            try stdout_w.flush();
            process.exit(1);
        },
        error.DurationTooLarge => {
            @branchHint(.cold);
            std.debug.print("error: --duration is too large (maximum {d} ms)\n", .{
                maximumDurationMs(commands.items.len),
            });
            process.exit(1);
        },
        error.MinSamplesZero => {
            @branchHint(.cold);
            exitSampleLimitError(error.MinSamplesZero);
        },
        error.MaxSamplesZero => {
            @branchHint(.cold);
            exitSampleLimitError(error.MaxSamplesZero);
        },
        error.MinSamplesExceedsMax => {
            @branchHint(.cold);
            exitSampleLimitError(error.MinSamplesExceedsMax);
        },
    };

    if (export_samples and json_path == null) {
        @branchHint(.cold);
        std.debug.print("error: --samples needs --json, which names the file\n", .{});
        process.exit(1);
    }
    if (input_path) |path| {
        checkInput(io, .cwd(), path) catch |err| {
            @branchHint(.cold);
            std.debug.print("error: cannot use '{s}' as input: {s}\n", .{ path, inputErrorMessage(err) });
            process.exit(1);
        };
        if (json_path != null and !std.unicode.utf8ValidateSlice(path)) {
            @branchHint(.cold);
            std.debug.print("error: --json needs the name of the input file in UTF-8\n", .{});
            process.exit(1);
        }
    }
    if (json_path != null) {
        if (prepare_command) |command| {
            if (firstCommandWithoutJsonText(&.{command}) != null) {
                @branchHint(.cold);
                std.debug.print("error: --json needs the --prepare command in UTF-8\n", .{});
                process.exit(1);
            }
        }
        if (firstCommandWithoutJsonText(commands.items)) |command_index| {
            @branchHint(.cold);
            std.debug.print(
                \\error: --json needs command text in UTF-8; command {d} is not
                \\hint: run it without --json
                \\
            , .{command_index + 1});
            process.exit(1);
        }
    }
    if (json_path) |path| {
        checkJsonDestination(io, .cwd(), path) catch |err| {
            @branchHint(.cold);
            reportJsonFileError(path, err);
            process.exit(1);
        };
    }

    var run_notes: std.ArrayList([]const u8) = .empty;
    if (max_samples_clamped_from) |requested| {
        try run_notes.append(arena, try std.fmt.allocPrint(arena, "--max-samples {d} capped at {d}", .{
            requested, help.max_samples_cap,
        }));
    }

    const counters = findCounters(io, stderr_w) catch return error.CliReported;

    const stderr_is_tty = Io.File.stderr().isTty(io) catch false;
    const no_color_env = init.environ.getPosix("NO_COLOR") != null;
    const clicolor_force_env = init.environ.getPosix("CLICOLOR_FORCE") != null;

    var child_exit_notifier: ?ChildExitNotifier = null;
    defer if (child_exit_notifier) |*notifier| notifier.deinit();
    if (allow_failures and !pidfdAvailable()) {
        child_exit_notifier = ChildExitNotifier.init() catch |err| {
            std.debug.print("error: cannot watch the direct command exit: {t}\n", .{err});
            return error.CliReported;
        };
    }

    var collection_storage = CollectionStorage.init(
        commands.items.len,
        max_samples,
        allow_failures,
    ) catch |err| {
        std.debug.print("error: cannot isolate benchmark collection memory: {t}\n", .{err});
        return error.CliReported;
    };
    defer collection_storage.deinit();
    for (commands.items, 0..) |*command, command_index| {
        command.samples = collection_storage.samplesFor(command_index);
        if (allow_failures) {
            const captures = collection_storage.failureBuffersFor(command_index);
            command.stderr_capture = captures.first;
            command.stderr_capture_spare = captures.second;
        }
    }

    var progress_mapping: ?DontForkMapping = null;
    defer if (progress_mapping) |*mapping| mapping.deinit();
    var bar: ?progress.ProgressBar = null;
    var terminal: ?Io.Terminal = null;
    if (!quiet) {
        terminal = Io.Terminal{
            .writer = stdout_w,
            .mode = switch (color) {
                .auto => try Io.Terminal.Mode.detect(
                    io,
                    .stdout(),
                    no_color_env,
                    clicolor_force_env,
                ),
                .never => .no_color,
                .ansi => .escape_codes,
            },
        };
    }
    if (progress.samplingShowsProgressBar(quiet, stderr_is_tty)) {
        const bar_mode = switch (color) {
            .auto => try Io.Terminal.Mode.detect(
                io,
                .stderr(),
                no_color_env,
                clicolor_force_env,
            ),
            .never => .no_color,
            .ansi => .escape_codes,
        };
        progress_mapping = DontForkMapping.init(progress.max_buffer_bytes) catch |err| {
            std.debug.print("error: cannot isolate progress memory: {t}\n", .{err});
            return error.CliReported;
        };
        bar = progress.ProgressBar.init(
            io,
            progress_mapping.?.memory,
            stderr_w,
            bar_mode,
            Io.File.stderr(),
        );
    }

    const environment = try init.environ.createPosixBlock(arena, .{ .zig_progress_fd = -1 });
    var launcher = launch.Launcher.init(environment.slice.ptr) catch |err| {
        std.debug.print("error: cannot prepare to start programs: {t}\n", .{err});
        process.exit(1);
    };
    defer launcher.deinit();
    launcher.input_path = if (input_path) |path| path.ptr else null;

    var preparation: ?Preparation = null;
    if (prepare_command) |command| {
        preparation = .{ .command = command, .launcher = launcher };
        preparation.?.launcher.input_path = "/dev/null";
    }

    const bench_config = CommandBenchmarkConfig{
        .launcher = &launcher,
        .min_samples = min_samples,
        .max_samples = max_samples,
        .group_budget_ns = group_budget_ns,
        .allow_failures = allow_failures,
        .warmup = warmup,
        .child_exit_notifier = if (child_exit_notifier) |*notifier| notifier else null,
        .preparation = if (preparation) |*p| p else null,
        .counters = counters,
    };

    const stop_reason = try benchmarkCommands(
        io,
        commands.items,
        bench_config,
        if (bar) |*b| b else null,
        stderr_w,
    );

    writeAllowedFailureNotes(stderr_w, commands.items) catch {};

    const first = commands.items[0].samples[0..commands.items[0].sample_count];
    const values = try arena.alloc(u64, first.len);
    const log_ratios = try arena.alloc(f64, first.len);
    for (commands.items, 0..) |*command, i| {
        const samples = command.samples[0..first.len];
        command.measurements = summarizeSamples(samples, values, counters);
        if (i > 0) command.changes = changesByRound(first, samples, log_ratios);
    }

    for (commands.items) |command| {
        if (command.perf_setup_first_error) |err| {
            const noun = if (command.perf_setup_skip_count == 1) "attempt" else "attempts";
            try run_notes.append(arena, try std.fmt.allocPrint(
                arena,
                "{d} measurement setup {s} for '{s}' failed before target start: {s}",
                .{
                    command.perf_setup_skip_count,
                    noun,
                    command.raw_cmd,
                    perfSetupFailureDetail(err),
                },
            ));
        }
    }

    if (warmup == 0) {
        try run_notes.append(arena, "--warmup 0; first measured run may include cold-start effects");
    }
    if (everyCommandHasOneSample(commands.items)) {
        try run_notes.append(arena, help.one_sample_note);
    }
    if (anyCommandTriggersOutlierNote(commands.items)) {
        try run_notes.append(arena, try std.fmt.allocPrint(
            arena,
            "outlier rate >={d:.0}% on {d}+ metrics; check system load or raise --warmup",
            .{ stats.high_outlier_percent, outlier_note_min_metrics },
        ));
    }

    help.printRunNotes(stderr_w, run_notes.items) catch {};

    const table_result = printCommandResults(stdout_w, terminal, commands.items);

    if (json_path) |path| {
        var file_buf: [json_file_buf_len]u8 = undefined;
        const existing_permissions = existingJsonFilePermissions(io, path) catch |err| {
            reportJsonFileError(path, err);
            return error.CliReported;
        };
        var atomic_file = std.Io.Dir.cwd().createFileAtomic(io, path, .{
            .permissions = existing_permissions orelse .default_file,
            .replace = true,
        }) catch |err| {
            reportJsonFileError(path, err);
            return error.CliReported;
        };
        defer atomic_file.deinit(io);
        if (existing_permissions) |permissions| {
            atomic_file.file.setPermissions(io, permissions) catch |err| {
                reportJsonFileError(path, err);
                return error.CliReported;
            };
        }
        var file_writer = atomic_file.file.writerStreaming(io, &file_buf);
        const json_config = JsonRunConfig{
            .duration_ms = duration_ms,
            .min_samples = min_samples,
            .max_samples = max_samples,
            .max_samples_requested = max_samples_clamped_from,
            .warmup = warmup,
            .allow_failures = allow_failures,
            .input = input_path,
            .prepare = if (prepare_command) |command| command.raw_cmd else null,
            .samples_stopped_by = if (export_samples) stop_reason else null,
        };
        printJsonOutput(&file_writer.interface, commands.items, json_config) catch |err| {
            reportJsonFileError(path, err);
            return error.CliReported;
        };
        file_writer.flush() catch |err| {
            reportJsonFileError(path, err);
            return error.CliReported;
        };
        atomic_file.replace(io) catch |err| {
            reportJsonFileError(path, err);
            return error.CliReported;
        };
        if (!quiet) try stdout_w.print("results written to {s}\n", .{path});
    }

    try table_result;
    try stdout_w.flush();
}

pub fn main(init: process.Init.Minimal) void {
    runMain(init) catch |err| {
        if (err != error.CliReported) reportUnhandledCliError(err);
        process.exit(1);
    };
}

// --- JSON output ---

const json_schema_version = 1;

const JsonRunConfig = struct {
    duration_ms: u64,
    min_samples: u64,
    max_samples: u64,
    max_samples_requested: ?u64,
    warmup: usize,
    allow_failures: bool,
    input: ?[]const u8 = null,
    prepare: ?[]const u8 = null,
    samples_stopped_by: ?StopReason = null,
};

fn firstCommandWithoutJsonText(commands: []const Command) ?usize {
    for (commands, 0..) |command, command_index| {
        if (!std.unicode.utf8ValidateSlice(command.raw_cmd)) return command_index;
    }
    return null;
}

fn printJsonOutput(w: *Io.Writer, commands: []Command, config: JsonRunConfig) !void {
    var s = std.json.Stringify{
        .writer = w,
        .options = .{ .whitespace = .indent_2 },
    };
    try s.beginObject();
    try s.objectField("schema_version");
    try s.write(json_schema_version);
    try s.objectField("zebrac_version");
    try s.write(help.version);
    try s.objectField("config");
    try writeJsonConfig(&s, config);
    if (config.samples_stopped_by) |reason| {
        try s.objectField("collection");
        try s.beginObject();
        try s.objectField("rounds");
        try s.write(commands[0].sample_count);
        try s.objectField("stopped_by");
        try s.write(@tagName(reason));
        try s.endObject();
    }
    try s.objectField("results");
    try s.beginArray();
    for (commands, 0..) |cmd, command_index| {
        try s.beginObject();
        try s.objectField("command");
        try s.write(cmd.raw_cmd);
        try s.objectField("sample_count");
        try s.write(cmd.sample_count);
        try s.objectField("failed_sample_count");
        try s.write(cmd.failed_sample_count);
        try s.objectField("argv");
        try s.write(cmd.argv);
        inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
            try s.objectField(field);
            try writeJsonMeasurement(&s, @field(cmd.measurements, field));
        }
        try s.objectField("ratios");
        try writeJsonRatios(&s, cmd.measurements);
        try s.objectField("compared_to_first");
        try writeJsonChanges(&s, cmd.changes);
        if (config.samples_stopped_by != null) {
            try s.objectField("samples");
            try writeJsonSamples(&s, cmd, commands.len, command_index);
        }
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

fn writeJsonConfig(s: *std.json.Stringify, config: JsonRunConfig) !void {
    try s.beginObject();
    try s.objectField("duration_ms");
    try s.write(config.duration_ms);
    try s.objectField("min_samples");
    try s.write(config.min_samples);
    try s.objectField("max_samples");
    try s.write(config.max_samples);
    try s.objectField("max_samples_cap");
    try s.write(help.max_samples_cap);
    try s.objectField("max_samples_requested");
    try s.write(config.max_samples_requested);
    try s.objectField("warmup");
    try s.write(config.warmup);
    try s.objectField("allow_failures");
    try s.write(config.allow_failures);
    try s.objectField("input");
    try s.write(config.input);
    try s.objectField("prepare");
    try s.write(config.prepare);
    try s.endObject();
}

fn writeJsonRatios(s: *std.json.Stringify, m: Command.Measurements) !void {
    try s.beginObject();
    try s.objectField("instructions_per_cycle");
    try s.write(stats.ratioOfTotals(m.instructions, m.cpu_cycles));
    try s.objectField("cache_misses_per_reference");
    try s.write(stats.ratioOfTotals(m.cache_misses, m.cache_references));
    try s.endObject();
}

fn writeJsonChanges(s: *std.json.Stringify, changes: ?Command.Changes) !void {
    const by_metric = changes orelse return s.write(null);
    try s.beginObject();
    inline for (comptime std.meta.fieldNames(Command.Changes)) |field| {
        try s.objectField(field);
        if (@field(by_metric, field)) |change| {
            try s.beginObject();
            try s.objectField("change");
            try s.write(change.center);
            try s.objectField("low");
            try s.write(if (change.range) |range| range.low else null);
            try s.objectField("high");
            try s.write(if (change.range) |range| range.high else null);
            try s.endObject();
        } else try s.write(null);
    }
    try s.endObject();
}

fn writeJsonSamples(
    s: *std.json.Stringify,
    command: Command,
    command_count: usize,
    command_index: usize,
) !void {
    const samples = command.samples[0..command.sample_count];
    const whitespace = s.options.whitespace;
    defer s.options.whitespace = whitespace;
    try s.beginObject();
    try s.objectField("position");
    try s.beginArray();
    s.options.whitespace = .minified;
    for (0..samples.len) |round| {
        const order = CommandRoundOrder.measured(command_count, round);
        try s.write(order.positionOf(command_index) + 1);
    }
    try s.endArray();
    const fields = [_][]const u8{"exit_code"} ++ comptime std.meta.fieldNames(Command.Measurements).*;
    inline for (fields) |name| {
        s.options.whitespace = whitespace;
        try s.objectField(name);
        const measured = if (comptime counterIndex(name) != null) @field(command.measurements, name) != null else true;
        if (measured) {
            try s.beginArray();
            s.options.whitespace = .minified;
            for (samples) |sample| try s.write(@field(sample, name));
            try s.endArray();
        } else try s.write(null);
    }
    s.options.whitespace = whitespace;
    try s.endObject();
}

fn writeJsonMeasurement(s: *std.json.Stringify, measurement: ?Measurement) !void {
    const m = measurement orelse return s.write(null);
    try s.beginObject();
    const fields = .{ "mean", "std_dev", "min", "max", "median", "q1", "q3", "outlier_count", "sample_count" };
    inline for (fields) |name| {
        try s.objectField(name);
        try s.write(@field(m, name));
    }
    try s.objectField("unit");
    try s.write(@tagName(m.unit));
    try s.endObject();
}

// --- Stderr capture and child waits ---

const StderrCapture = struct {
    bytes: []const u8,
    truncated: bool,
};

const StderrCaptureBuf = struct {
    storage: []u8,
    len: usize = 0,
    truncated: bool = false,

    fn reset(self: *StderrCaptureBuf) void {
        self.len = 0;
        self.truncated = false;
    }

    fn append(self: *StderrCaptureBuf, data: []const u8) void {
        if (self.truncated) return;
        const room = self.storage.len -| self.len;
        if (room == 0) {
            self.truncated = true;
            return;
        }
        const take = @min(data.len, room);
        @memcpy(self.storage[self.len..][0..take], data[0..take]);
        self.len += take;
        if (take < data.len) self.truncated = true;
    }

    fn view(self: *const StderrCaptureBuf) StderrCapture {
        return .{
            .bytes = self.storage[0..self.len],
            .truncated = self.truncated,
        };
    }
};

fn posixWaitStatusToTerm(status: u32) process.Child.Term {
    const W = std.os.linux.W;
    return if (W.IFEXITED(status))
        .{ .exited = W.EXITSTATUS(status) }
    else if (W.IFSIGNALED(status))
        .{ .signal = W.TERMSIG(status) }
    else if (W.IFSTOPPED(status))
        .{ .stopped = W.STOPSIG(status) }
    else
        .{ .unknown = status };
}

fn closeChildPipes(child: *process.Child) void {
    if (child.stdin) |stdin_file| {
        _ = std.os.linux.close(stdin_file.handle);
        child.stdin = null;
    }
    if (child.stdout) |stdout_file| {
        _ = std.os.linux.close(stdout_file.handle);
        child.stdout = null;
    }
    if (child.stderr) |stderr_file| {
        _ = std.os.linux.close(stderr_file.handle);
        child.stderr = null;
    }
    child.id = null;
}

fn startTarget(
    launcher: *launch.Launcher,
    program: *const launch.Program,
    streams: launch.Streams,
    request_resource_usage: bool,
) launch.StartError!process.Child {
    return .{
        .id = try launcher.start(program, streams),
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = if (streams.stderr) |pipe| .{ .handle = pipe[0], .flags = .{ .nonblocking = false } } else null,
        .request_resource_usage_statistics = request_resource_usage,
    };
}

fn waitMeasuredChild(
    io: Io,
    child: *process.Child,
    start: Io.Timestamp,
) !TargetWaitResult {
    const waited = try waitChild(io, child);
    return .{
        .term = waited.term,
        .duration = start.durationTo(waited.ended),
    };
}

const DirectChildWait = struct {
    term: process.Child.Term,
    ended: Io.Timestamp,
};

fn waitChild(io: Io, child: *process.Child) !DirectChildWait {
    return waitChildWith(io, child, {}, struct {
        fn wait(_: void, waiting_child: *process.Child) !process.Child.Term {
            return (try wait4Child(waiting_child, 0)) orelse error.TargetWaitFailed;
        }
    }.wait);
}

fn waitChildWith(
    io: Io,
    child: *process.Child,
    context: anytype,
    comptime wait_fn: anytype,
) !DirectChildWait {
    errdefer child.kill(io);
    const term = try wait_fn(context, child);
    const ended: Io.Timestamp = .now(io, .awake);
    closeChildPipes(child);
    return .{ .term = term, .ended = ended };
}

fn readAvailableStderr(stderr_fd: fd_t, buf: *StderrCaptureBuf) !bool {
    var scratch: [stderr_pipe_read_scratch]u8 = undefined;
    var drained: usize = 0;
    while (drained < max_stderr_drain_per_poll) {
        const n = std.posix.read(stderr_fd, &scratch) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return err,
        };
        if (n == 0) return true;
        buf.append(scratch[0..n]);
        drained += n;
    }
    return false;
}

const FcntlError = error{FcntlFailed};
const PidfdError = error{PidfdOpenFailed};
const ChildExitNotifierError = error{ChildExitNotifierFailed};

fn notifyChildExit(_: std.os.linux.SIG) callconv(.c) void {
    const fd = sigchld_notification_fd.load(.monotonic);
    if (fd == -1) return;
    const byte = [_]u8{1};
    _ = std.os.linux.write(fd, &byte, byte.len);
}

const ChildExitNotifier = struct {
    read_fd: fd_t,
    write_fd: fd_t,
    previous_action: std.posix.Sigaction,

    fn init() ChildExitNotifierError!ChildExitNotifier {
        std.debug.assert(sigchld_notification_fd.load(.monotonic) == -1);
        var fds: [2]fd_t = undefined;
        const pipe_result = std.os.linux.pipe2(&fds, .{
            .NONBLOCK = true,
            .CLOEXEC = true,
        });
        if (std.os.linux.errno(pipe_result) != .SUCCESS)
            return error.ChildExitNotifierFailed;
        errdefer {
            _ = std.os.linux.close(fds[0]);
            _ = std.os.linux.close(fds[1]);
        }

        var previous_action: std.posix.Sigaction = undefined;
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = notifyChildExit },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.NOCLDSTOP | std.posix.SA.RESTART,
        };
        sigchld_notification_fd.store(fds[1], .monotonic);
        std.posix.sigaction(.CHLD, &action, &previous_action);
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .previous_action = previous_action,
        };
    }

    fn deinit(self: *ChildExitNotifier) void {
        sigchld_notification_fd.store(-1, .monotonic);
        std.posix.sigaction(.CHLD, &self.previous_action, null);
        _ = std.os.linux.close(self.read_fd);
        _ = std.os.linux.close(self.write_fd);
        self.* = undefined;
    }

    fn prepare(self: *ChildExitNotifier) ChildExitNotifierError!void {
        var buf: [64]u8 = undefined;
        while (true) {
            _ = std.posix.read(self.read_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return error.ChildExitNotifierFailed,
            };
        }
    }
};

fn openPidfd(pid: std.os.linux.pid_t) PidfdError!fd_t {
    const result = std.os.linux.pidfd_open(pid, 0);
    return switch (std.os.linux.errno(result)) {
        .SUCCESS => @intCast(result),
        else => error.PidfdOpenFailed,
    };
}

fn pidfdAvailable() bool {
    const fd = openPidfd(std.os.linux.getpid()) catch return false;
    _ = std.os.linux.close(fd);
    return true;
}

fn getFileStatusFlags(fd: fd_t) FcntlError!u32 {
    const rc = std.os.linux.fcntl(fd, std.os.linux.F.GETFL, 0);
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.FcntlFailed,
    };
}

fn setFileStatusFlags(fd: fd_t, flags: u32) FcntlError!void {
    const rc = std.os.linux.fcntl(fd, std.os.linux.F.SETFL, flags);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => return error.FcntlFailed,
    }
}

fn wait4Child(
    child: *process.Child,
    flags: u32,
) error{TargetWaitFailed}!?process.Child.Term {
    const pid: std.os.linux.pid_t = @intCast(child.id.?);
    while (true) {
        var status: u32 = undefined;
        var ru: std.os.linux.rusage = undefined;
        const ru_ptr: ?*std.os.linux.rusage = if (child.request_resource_usage_statistics) &ru else null;
        const waited = std.os.linux.wait4(pid, @ptrCast(&status), flags, ru_ptr);
        switch (std.os.linux.errno(waited)) {
            .SUCCESS => {
                if (waited == 0) return null;
                if (child.request_resource_usage_statistics) child.resource_usage_statistics.rusage = ru;
                return posixWaitStatusToTerm(status);
            },
            .INTR => continue,
            else => return error.TargetWaitFailed,
        }
    }
}

fn waitChildAndDrainStderr(
    io: Io,
    child: *process.Child,
    start: Io.Timestamp,
    capture_buf: *StderrCaptureBuf,
    child_exit_notifier: ?*ChildExitNotifier,
) !TargetWaitResult {
    return waitChildAndDrainStderrWithPidfd(
        io,
        child,
        start,
        capture_buf,
        true,
        child_exit_notifier,
    );
}

fn waitChildAndDrainStderrWithPidfd(
    io: Io,
    child: *process.Child,
    start: Io.Timestamp,
    capture_buf: *StderrCaptureBuf,
    try_pidfd: bool,
    child_exit_notifier: ?*ChildExitNotifier,
) !TargetWaitResult {
    var child_reaped = false;
    errdefer if (child_reaped) closeChildPipes(child) else child.kill(io);
    const stderr_fd = child.stderr.?.handle;
    const pid: std.os.linux.pid_t = @intCast(child.id.?);
    const pidfd: ?fd_t = if (try_pidfd) openPidfd(pid) catch null else null;
    defer if (pidfd) |fd| {
        _ = std.os.linux.close(fd);
    };
    const exit_fd = pidfd orelse if (child_exit_notifier) |notifier|
        notifier.read_fd
    else
        return error.TargetWaitFailed;
    const initial_flags = getFileStatusFlags(stderr_fd) catch return error.TargetWaitFailed;
    const nonblock: u32 = @bitCast(std.os.linux.O{ .NONBLOCK = true });
    setFileStatusFlags(stderr_fd, initial_flags | nonblock) catch
        return error.TargetWaitFailed;

    var term: process.Child.Term = undefined;
    var duration: Io.Duration = undefined;

    while (!child_reaped) {
        var poll_fds = [_]std.posix.pollfd{
            .{
                .fd = stderr_fd,
                .events = std.posix.POLL.IN | std.posix.POLL.HUP,
                .revents = 0,
            },
            .{
                .fd = exit_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };
        _ = try std.posix.poll(&poll_fds, -1);
        if (poll_fds[0].revents & std.posix.POLL.NVAL != 0 or
            poll_fds[1].revents & std.posix.POLL.NVAL != 0)
        {
            return error.TargetWaitFailed;
        }
        if (pidfd == null and poll_fds[1].revents != 0) {
            try child_exit_notifier.?.prepare();
        }

        if (try wait4Child(child, std.os.linux.W.NOHANG)) |waited_term| {
            term = waited_term;
            duration = start.untilNow(io, .awake);
            child_reaped = true;
        }

        const pipe_eof = try readAvailableStderr(stderr_fd, capture_buf);
        if (pipe_eof and !child_reaped) {
            term = (try wait4Child(child, 0)).?;
            duration = start.untilNow(io, .awake);
            child_reaped = true;
        }
    }

    try setFileStatusFlags(stderr_fd, initial_flags);
    closeChildPipes(child);

    return .{
        .term = term,
        .duration = duration,
    };
}

fn writeCapturedStderr(w: *Io.Writer, bytes: []const u8, truncated: bool) !void {
    if (bytes.len == 0 and !truncated) return;
    if (truncated) {
        try w.print(
            \\────────────── truncated stderr ──────────────
            \\{s}
            \\──────────────────────────────────────────────
            \\
        , .{bytes});
    } else {
        try w.print(
            \\─────────────────── stderr ───────────────────
            \\{s}
            \\──────────────────────────────────────────────
            \\
        , .{bytes});
    }
}

fn writeAllowedFailureNote(w: *Io.Writer, command: Command) !void {
    const sample_index = command.first_failure_sample orelse return;
    try w.print("\nnote: sample {d} for '{s}' exited {d}\n", .{
        sample_index,
        command.raw_cmd,
        command.first_failure_exit_code,
    });
    const captured = command.first_failure_stderr.?;
    try writeCapturedStderr(w, captured.bytes, captured.truncated);

    const later_failures = command.failed_sample_count - 1;
    if (later_failures == 1) {
        try w.print("\nnote: 1 more failed sample for '{s}' (stderr omitted)\n", .{command.raw_cmd});
    } else if (later_failures > 1) {
        try w.print("\nnote: {d} more failed samples for '{s}' (stderr omitted)\n", .{
            later_failures,
            command.raw_cmd,
        });
    }
}

fn writeAllowedFailureNotes(w: *Io.Writer, commands: []const Command) !void {
    for (commands) |command| {
        try writeAllowedFailureNote(w, command);
    }
    try w.flush();
}

// --- CPU counters ---

const PerfSampleResetError = error{
    BadLeaderFd,
    DisableBeforeSpawnFailed,
    ResetFailed,
};

const PerfSampleDisableError = error{
    BadLeaderFd,
    DisableAfterSpawnFailed,
};

fn perfGroupIoctl(leader_fd: fd_t, request: u32) error{IoctlFailed}!void {
    const rc = std.os.linux.ioctl(leader_fd, request, PERF.IOC_FLAG_GROUP);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => return error.IoctlFailed,
    }
}

fn resetPerfGroupBeforeSample(leader_fd: fd_t) PerfSampleResetError!void {
    if (leader_fd == -1) return error.BadLeaderFd;
    perfGroupIoctl(leader_fd, PERF.EVENT_IOC.DISABLE) catch return error.DisableBeforeSpawnFailed;
    perfGroupIoctl(leader_fd, PERF.EVENT_IOC.RESET) catch return error.ResetFailed;
}

fn disablePerfGroupAfterSample(leader_fd: fd_t) PerfSampleDisableError!void {
    if (leader_fd == -1) return error.BadLeaderFd;
    perfGroupIoctl(leader_fd, PERF.EVENT_IOC.DISABLE) catch return error.DisableAfterSpawnFailed;
}

fn perfSetupFailureDetail(err: PerfSampleResetError) []const u8 {
    return switch (err) {
        error.BadLeaderFd => "perf group leader is not open",
        error.DisableBeforeSpawnFailed => "PERF_EVENT_IOC.DISABLE failed",
        error.ResetFailed => "PERF_EVENT_IOC.RESET failed",
    };
}

fn writePerfSetupFailuresExcept(
    w: *Io.Writer,
    commands: []const Command,
    skip_command_index: ?usize,
) !void {
    for (commands, 0..) |command, command_index| {
        if (skip_command_index == command_index) continue;
        const err = command.perf_setup_first_error orelse continue;
        const noun = if (command.perf_setup_skip_count == 1) "attempt" else "attempts";
        try w.print(
            "note: {d} earlier measurement setup {s} for '{s}' failed before target start: {s}\n",
            .{
                command.perf_setup_skip_count,
                noun,
                command.raw_cmd,
                perfSetupFailureDetail(err),
            },
        );
    }
}

fn printCollectionNotesOnStop(
    stderr_w: *Io.Writer,
    commands: []const Command,
) void {
    printCollectionNotesOnStopExceptPerf(stderr_w, commands, null);
}

fn printCollectionNotesOnStopExceptPerf(
    stderr_w: *Io.Writer,
    commands: []const Command,
    skip_command_index: ?usize,
) void {
    for (commands) |command| {
        writeAllowedFailureNote(stderr_w, command) catch {};
    }
    writePerfSetupFailuresExcept(stderr_w, commands, skip_command_index) catch {};
    stderr_w.flush() catch {};
}

fn perfIoctlSkipLimit(max_samples: u64) u32 {
    const scaled = max_samples *| 2;
    return @intCast(@max(perf_ioctl_skip_limit_min, @min(scaled, perf_ioctl_skip_limit_max)));
}

fn writePerfReadFailure(w: *Io.Writer, failure: PerfReadFailure) !void {
    const counter_name = perf_measurements[failure.counter_index].name;
    switch (failure.reason) {
        .read => |err| switch (err) {
            error.ShortPerfRead => try w.print(
                "\nerror: incomplete read from perf counter '{s}' (expected {d} bytes)\n" ++
                    "hint: perf counter was reset or closed before the value could be read; close other perf tools or try again\n",
                .{ counter_name, @sizeOf(PerfCounterRead) },
            ),
            else => try w.print("\nerror: cannot read perf counter '{s}': {t}\n", .{ counter_name, err }),
        },
        .schedule => |timing| if (timing.time_running == 0) {
            try w.print(
                "\nerror: perf counter '{s}' never ran; the counters may not all fit on this CPU, or another perf tool may be using them\n",
                .{counter_name},
            );
        } else {
            try w.print(
                "\nerror: perf counter '{s}' ran for only {d} of {d} enabled ns; zebrac will not report an estimated count\n",
                .{ counter_name, timing.time_running, timing.time_enabled },
            );
        },
    }
}

fn printSampleMeasurementFailure(failure: SampleMeasurementFailure) void {
    switch (failure) {
        .perf_disable => |err| {
            const detail: []const u8 = switch (err) {
                error.BadLeaderFd => "perf group leader is not open",
                error.DisableAfterSpawnFailed => "PERF_EVENT_IOC.DISABLE failed",
            };
            std.debug.print("\nerror: cannot finish perf measurement: {s}\n", .{detail});
        },
        .perf_read => |read_failure| {
            var buf: [512]u8 = undefined;
            var text = Io.Writer.fixed(&buf);
            writePerfReadFailure(&text, read_failure) catch {};
            std.debug.print("{s}", .{text.buffered()});
        },
        .missing_resource_usage => std.debug.print(
            "\nerror: wait4 returned no resource-use data for the measured target\n",
            .{},
        ),
    }
}

fn perfOpenReason(errno: std.os.linux.E) []const u8 {
    return switch (errno) {
        .ACCES, .PERM => "permission denied",
        .NOENT, .NODEV, .OPNOTSUPP => "not supported on this CPU; virtual machines often hide them",
        .INVAL => "refused by the kernel; this CPU may not offer them, or not all at once",
        .NOSYS => "this kernel has no perf_event_open",
        .BUSY => "in exclusive use by another process",
        .MFILE => "the process has too many open files",
        .NFILE => "the system has too many open files",
        .NOMEM => "the kernel has no memory left for them",
        else => std.enums.tagName(std.os.linux.E, errno) orelse "unknown kernel error",
    };
}

fn permissionHint(buf: *[160]u8, paranoid_level: ?i32) []const u8 {
    const level = paranoid_level orelse
        return "they need kernel.perf_event_paranoid at 2 or lower, and a container or security policy can block them";
    return (if (level > perf_paranoid_limit)
        std.fmt.bufPrint(buf, "kernel.perf_event_paranoid is {d}, and they need {d} or lower: sudo sysctl kernel.perf_event_paranoid={d}", .{ level, perf_paranoid_limit, perf_paranoid_limit })
    else
        std.fmt.bufPrint(buf, "kernel.perf_event_paranoid is {d}, which is low enough; a container or security policy may block them", .{level})) catch unreachable;
}

fn readPerfParanoidLevel(io: Io) ?i32 {
    var buf: [16]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/sys/kernel/perf_event_paranoid", &buf) catch return null;
    return std.fmt.parseInt(i32, std.mem.trim(u8, text, " \n"), 10) catch null;
}

fn perfEventAttrForGroupMember(config: PERF.COUNT.HW, is_leader: bool) std.os.linux.perf_event_attr {
    return .{
        .type = PERF.TYPE.HARDWARE,
        .config = @intFromEnum(config),
        .read_format = perf_read_total_time_enabled | perf_read_total_time_running,
        .flags = .{
            .disabled = is_leader,
            .exclude_kernel = true,
            .exclude_hv = true,
            .inherit = true,
            .enable_on_exec = true,
        },
    };
}

fn closePerfFds(fds: []fd_t) void {
    for (fds) |*fd| {
        if (fd.* != -1) {
            _ = std.os.linux.close(fd.*);
            fd.* = -1;
        }
    }
}

const PerfGroupOpenFailure = struct {
    counter_index: usize,
    errno: std.os.linux.E,
};

fn openPerfEvent(
    _: void,
    attr: *std.os.linux.perf_event_attr,
    group_fd: fd_t,
) usize {
    return std.os.linux.perf_event_open(attr, 0, -1, group_fd, PERF.FLAG.FD_CLOEXEC);
}

fn openPerfGroupWith(
    fds: *[perf_measurements.len]fd_t,
    counters: Counters,
    context: anytype,
    comptime open_fn: anytype,
) ?PerfGroupOpenFailure {
    var leader: fd_t = -1;
    for (perf_measurements, fds, 0..) |measurement, *perf_fd, i| {
        if (!counters.isSet(i)) continue;
        var attr = perfEventAttrForGroupMember(measurement.config, leader == -1);
        const rc = open_fn(context, &attr, leader);
        const errno = std.os.linux.errno(rc);
        if (errno != .SUCCESS) {
            closePerfFds(fds);
            return .{ .counter_index = i, .errno = errno };
        }
        perf_fd.* = @intCast(rc);
        if (leader == -1) leader = perf_fd.*;
    }
    return null;
}

fn openPerfGroup(io: Io, fds: *[perf_measurements.len]fd_t, counters: Counters) error{PerfOpenFailed}!void {
    const failure = openPerfGroupWith(fds, counters, {}, openPerfEvent) orelse return;
    return reportPerfOpenFailure(io, failure);
}

fn reportPerfOpenFailure(io: Io, failure: PerfGroupOpenFailure) error{PerfOpenFailed} {
    const name = perf_measurements[failure.counter_index].name;
    std.debug.print("\nerror: cannot open perf counter '{s}': {s}\n", .{ name, perfOpenReason(failure.errno) });
    if (isDenied(failure.errno)) {
        var buf: [160]u8 = undefined;
        std.debug.print("hint: {s}\n", .{permissionHint(&buf, readPerfParanoidLevel(io))});
    }
    return error.PerfOpenFailed;
}

const FoundCounters = struct {
    counters: Counters = .empty,
    refusal: ?PerfGroupOpenFailure = null,
};

fn findCountersWith(context: anytype, comptime open_fn: anytype) union(enum) { found: FoundCounters, failure: PerfGroupOpenFailure } {
    var found: FoundCounters = .{};
    for (0..perf_measurements.len) |i| {
        var fds: [perf_measurements.len]fd_t = @splat(-1);
        defer closePerfFds(&fds);
        var group = found.counters;
        group.set(i);
        if (openPerfGroupWith(&fds, group, context, open_fn)) |refusal| {
            if (!isLastingRefusal(refusal.errno)) return .{ .failure = refusal };
            if (found.refusal == null) found.refusal = refusal;
        } else found.counters = group;
    }
    return .{ .found = found };
}

fn isDenied(errno: std.os.linux.E) bool {
    return errno == .ACCES or errno == .PERM;
}

fn isLastingRefusal(errno: std.os.linux.E) bool {
    return switch (errno) {
        .ACCES, .PERM, .NOENT, .NODEV, .OPNOTSUPP, .INVAL, .NOSYS => true,
        else => false,
    };
}

fn findCounters(io: Io, stderr_w: *Io.Writer) error{PerfOpenFailed}!Counters {
    switch (findCountersWith({}, openPerfEvent)) {
        .failure => |failure| return reportPerfOpenFailure(io, failure),
        .found => |found| {
            const refusal = found.refusal orelse return found.counters;
            writeMissingCounters(stderr_w, found.counters, refusal.errno, readPerfParanoidLevel(io)) catch {};
            return found.counters;
        },
    }
}

fn writeMissingCounters(w: *Io.Writer, counters: Counters, errno: std.os.linux.E, paranoid_level: ?i32) !void {
    var buf: [160]u8 = undefined;
    var line = Io.Writer.fixed(&buf);
    if (counters.count() == 0) {
        try line.writeAll("no CPU counters");
    } else {
        try line.writeAll("without");
        var separator: []const u8 = " ";
        for (perf_measurements, 0..) |measurement, i| {
            if (counters.isSet(i)) continue;
            try line.print("{s}{s}", .{ separator, measurement.name });
            separator = ", ";
        }
    }
    try line.print(": {s}", .{perfOpenReason(errno)});
    var hint_buf: [160]u8 = undefined;
    const lines = [_][]const u8{ line.buffered(), permissionHint(&hint_buf, paranoid_level) };
    try help.printRunNotes(w, lines[0..if (isDenied(errno)) 2 else 1]);
}

const PerfReadResult = union(enum) {
    values: [perf_measurements.len]u64,
    failure: PerfReadFailure,
};

fn readSamplePerfCounters(fds: *const [perf_measurements.len]fd_t, counters: Counters) PerfReadResult {
    var values: [perf_measurements.len]u64 = @splat(0);
    var set = counters.iterator(.{});
    while (set.next()) |i| {
        const result = readPerfFd(fds[i]) catch |err| {
            return .{ .failure = .{
                .counter_index = i,
                .reason = .{ .read = err },
            } };
        };
        values[i] = perfCounterValue(result) catch {
            return .{ .failure = .{
                .counter_index = i,
                .reason = .{ .schedule = .{
                    .time_enabled = result.time_enabled,
                    .time_running = result.time_running,
                } },
            } };
        };
    }
    return .{ .values = values };
}

const PerfCounterRead = extern struct {
    value: u64,
    time_enabled: u64,
    time_running: u64,
};

fn perfCounterValue(result: PerfCounterRead) error{ NotScheduled, Multiplexed }!u64 {
    if (result.time_running == 0) return error.NotScheduled;
    if (result.time_running != result.time_enabled) return error.Multiplexed;
    return result.value;
}

fn readPerfFd(fd: fd_t) PerfFdReadError!PerfCounterRead {
    var result: PerfCounterRead = undefined;
    const n = try std.posix.read(fd, std.mem.asBytes(&result));
    if (n != @sizeOf(PerfCounterRead)) return error.ShortPerfRead;
    return result;
}

// --- Table rows ---

fn printMeasurement(
    terminal: Io.Terminal,
    layout: TableLayout,
    m: Measurement,
    name: []const u8,
    cell: ?ChangeCell,
) !void {
    const w = terminal.writer;
    const color_enabled = terminal.mode != .no_color;
    var vis: usize = 0;
    var unit_buf: [32]u8 = undefined;

    try w.splatByteAll(' ', row_indent);
    try w.writeAll(name);
    vis = row_indent + name.len;
    try TableLayout.padVis(w, &vis, layout.name_w);

    try TableLayout.gap(w, &vis);
    try writeUnitAligned(terminal, w, &vis, .right, layout.meanSepVis(), m.mean, m.unit, .bright_green, color_enabled, &unit_buf);
    try w.writeAll(sep_mean);
    vis = layout.meanSepVis() + visibleLen(sep_mean);
    try writeUnitAligned(terminal, w, &vis, .left, 0, shownSpread(m), m.unit, .green, color_enabled, &unit_buf);
    try TableLayout.padVis(w, &vis, layout.stdColEndVis());

    try TableLayout.gap(w, &vis);
    try writeUnitAligned(terminal, w, &vis, .right, layout.minSepVis(), @floatFromInt(m.min), m.unit, .cyan, color_enabled, &unit_buf);
    try w.writeAll(sep_minmax);
    vis = layout.minSepVis() + visibleLen(sep_minmax);
    try writeUnitAligned(terminal, w, &vis, .left, 0, @floatFromInt(m.max), m.unit, .magenta, color_enabled, &unit_buf);
    try TableLayout.padVis(w, &vis, layout.minMaxColEndVis());

    var outlier_buf: [32]u8 = undefined;
    const share = outlierShareText(&outlier_buf, m);
    const count_w: usize = @intCast(std.fmt.count("{d}", .{m.outlier_count}));
    try TableLayout.padVis(w, &vis, layout.outlierCountEndVis() - count_w);
    try terminal.setColor(if (m.hasManyOutliers()) .yellow else .dim);
    try w.print("{d}", .{m.outlier_count});
    vis += count_w;
    try TableLayout.padVis(w, &vis, layout.outlierEndVis() - share.len);
    try w.writeAll(share);
    try terminal.setColor(.reset);
    vis = layout.outlierEndVis();

    if (cell) |c| try writeChange(w, terminal, &vis, layout, c);

    try terminal.setColor(.reset);
    try w.writeAll("\n");
}

fn printNum3SigFigs(w: *std.Io.Writer, num: f64) !void {
    if (!std.math.isFinite(num)) {
        try w.writeAll("n/a");
        return;
    }
    if (num >= 99.95) {
        try w.print("{d:.0}", .{num});
    } else if (num >= 9.995) {
        try w.print("{d:.1}", .{num});
    } else {
        try w.print("{d:.2}", .{num});
    }
}

// --- Tests ---

fn sampleWith(comptime field: []const u8, value: u64) Sample {
    var s = std.mem.zeroes(Sample);
    @field(s, field) = value;
    return s;
}

fn testMeasurement(unit: Measurement.Unit) Measurement {
    return .{
        .q1 = 1,
        .median = 2,
        .q3 = 3,
        .min = 1,
        .max = 3,
        .mean = 2,
        .std_dev = 0,
        .outlier_count = 0,
        .sample_count = 2,
        .unit = unit,
    };
}

fn measurementsFill(each: Measurement) Command.Measurements {
    var out: Command.Measurements = undefined;
    inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
        @field(out, field) = each;
    }
    return out;
}

fn measurementsFromParts(wall: Measurement, rss: Measurement, count: Measurement) Command.Measurements {
    return .{
        .wall_time = wall,
        .cpu_time = wall,
        .peak_rss = rss,
        .minor_faults = count,
        .major_faults = count,
        .cpu_cycles = count,
        .instructions = count,
        .cache_references = count,
        .cache_misses = count,
        .branch_misses = count,
    };
}

fn expectScaledDisplay(x: f64, unit: Measurement.Unit, want: []const u8) !void {
    var buf: [32]u8 = undefined;
    const s = scaleUnit(x, unit);
    var w = std.Io.Writer.fixed(&buf);
    try printNum3SigFigs(&w, s.val);
    try w.writeAll(s.suffix);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "[edge] - [table values]: a value that rounds up keeps three digits" {
    const cases = [_]struct { x: f64, unit: Measurement.Unit, want: []const u8 }{
        .{ .x = 9_994_999, .unit = .nanoseconds, .want = "9.99ms" },
        .{ .x = 9_995_000, .unit = .nanoseconds, .want = "10.0ms" },
        .{ .x = 9_999_999, .unit = .nanoseconds, .want = "10.0ms" },
        .{ .x = 99_949_999, .unit = .nanoseconds, .want = "99.9ms" },
        .{ .x = 99_950_000, .unit = .nanoseconds, .want = "100ms" },
        .{ .x = 999_499_999, .unit = .nanoseconds, .want = "999ms" },
        .{ .x = 999_500_000, .unit = .nanoseconds, .want = "1.00s" },
        .{ .x = 9.996, .unit = .count, .want = "10.0" },
        .{ .x = 99.96, .unit = .count, .want = "100" },
        .{ .x = 9_996_000, .unit = .bytes, .want = "10.0MB" },
        .{ .x = 999.4, .unit = .count, .want = "999" },
        .{ .x = 999.5, .unit = .count, .want = "1.00K" },
        .{ .x = 999.7, .unit = .nanoseconds, .want = "1.00µs" },
    };
    for (cases) |c| try expectScaledDisplay(c.x, c.unit, c.want);
}

fn commandWithOnlyWallOutlierPct(sample_count: u64, outlier_count: u64) Command {
    var wall = testMeasurement(.nanoseconds);
    wall.sample_count = sample_count;
    wall.outlier_count = outlier_count;
    const normal = testMeasurement(.count);
    return .{
        .raw_cmd = "cmd",
        .argv = &.{},
        .measurements = measurementsFromParts(wall, normal, normal),
        .sample_count = @intCast(sample_count),
        .failed_sample_count = 0,
    };
}

fn withPipe(comptime op: *const fn (fd_t) anyerror!void) !void {
    var pipefd: [2]i32 = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&pipefd)));
    defer {
        _ = std.os.linux.close(pipefd[0]);
        _ = std.os.linux.close(pipefd[1]);
    }
    try op(pipefd[0]);
}

fn stripAnsiForTest(input: []const u8, out: *[256]u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '\x1b') {
            i += 1;
            while (i < input.len and input[i] != 'm') : (i += 1) {}
            if (i < input.len) i += 1;
            continue;
        }
        out[o] = input[i];
        o += 1;
        i += 1;
    }
    return out[0..o];
}

fn changeForTest(center: f64, low: f64, high: f64) Change {
    return .{ .center = center, .range = .{ .low = low, .high = high } };
}

fn changesFill(each: ?Change) Command.Changes {
    var out: Command.Changes = .{};
    inline for (comptime std.meta.fieldNames(Command.Changes)) |field| @field(out, field) = each;
    return out;
}

fn expectPercent(want: []const u8, fraction: f64) !void {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(want, percentText(&buf, fraction));
}

fn expectChangeCell(cell: ChangeCell, change: []const u8, range: []const u8, clear: bool) !void {
    var low_buf: [64]u8 = undefined;
    var high_buf: [64]u8 = undefined;
    var range_buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings(change, cell.changeText(&low_buf));
    const range_text = if (cell.range()) |r|
        try std.fmt.bufPrint(&range_buf, "{s}{s}{s}", .{ percentText(&low_buf, r.low), sep_minmax, percentText(&high_buf, r.high) })
    else if (cell.lacksOnlyRange()) "n/a" else "";
    try std.testing.expectEqualStrings(range, range_text);
    try std.testing.expectEqual(clear, cell.isClear());
}

fn tableFixture(
    q1: u64,
    median: u64,
    q3: u64,
    min: u64,
    max: u64,
    mean: f64,
    std_dev: f64,
    unit: Measurement.Unit,
) Measurement {
    return .{
        .q1 = q1,
        .median = median,
        .q3 = q3,
        .min = min,
        .max = max,
        .mean = mean,
        .std_dev = std_dev,
        .outlier_count = 0,
        .sample_count = 8,
        .unit = unit,
    };
}

const TableFixtures = struct {
    const wall = tableFixture(640_000, 659_000, 677_000, 638_000, 719_000, 659_000, 27_800, .nanoseconds);
    const rss = tableFixture(1_150_000, 1_150_000, 1_150_000, 1_150_000, 1_220_000, 1_160_000, 23_200, .bytes);
    const faults = tableFixture(60, 62, 63, 60, 63, 62.3, 0.58, .count);
    const cycles = tableFixture(400_000, 584_000, 700_000, 334_000, 795_000, 584_000, 233_000, .count);
    const zero_delta_rss = tableFixture(1_200_000, 1_220_000, 1_240_000, 1_190_000, 1_300_000, 1_220_000, 25_000, .bytes);
};

fn tableFixtureMeasurements(major_faults: Measurement) Command.Measurements {
    var out = measurementsFill(TableFixtures.wall);
    out.peak_rss = TableFixtures.rss;
    out.minor_faults = TableFixtures.faults;
    out.cpu_cycles = TableFixtures.cycles;
    out.major_faults = major_faults;
    return out;
}

fn renderResultsTableForTest(
    buf: *[8192]u8,
    measurements: Command.Measurements,
    changes: ?Command.Changes,
    mode: Io.Terminal.Mode,
    show_major_faults: bool,
) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    const term = Io.Terminal{ .writer = &w, .mode = mode };
    try printResultsTable(
        &w,
        term,
        TableLayout.compute(measurements, changes, changes != null, show_major_faults, true),
        measurements,
        changes,
        changes != null,
        show_major_faults,
        true,
    );
    return w.buffered();
}

fn visibleIndexOfUtf8(haystack: []const u8, needle: []const u8) ?usize {
    var vis: usize = 0;
    var i: usize = 0;
    while (i < haystack.len) {
        if (std.mem.startsWith(u8, haystack[i..], needle)) return vis;
        advanceVisibleColumn(haystack, &i, &vis);
    }
    return null;
}

fn advanceVisibleColumn(s: []const u8, i: *usize, vis: *usize) void {
    if (i.* >= s.len) return;
    if (s[i.*] == '\x1b' and i.* + 1 < s.len and s[i.* + 1] == '[') {
        i.* += 2;
        while (i.* < s.len and s[i.*] != 'm') i.* += 1;
        if (i.* < s.len) i.* += 1;
        return;
    }
    const cp_len = std.unicode.utf8CodepointSequenceLength(s[i.*]) catch 1;
    i.* += cp_len;
    vis.* += 1;
}

fn isTableDataRow(vis_line: []const u8) bool {
    return std.mem.startsWith(u8, vis_line, "  wall_") or
        std.mem.startsWith(u8, vis_line, "  peak_") or
        std.mem.startsWith(u8, vis_line, "  minor_") or
        std.mem.startsWith(u8, vis_line, "  major_") or
        std.mem.startsWith(u8, vis_line, "  cpu_") or
        std.mem.startsWith(u8, vis_line, "  instr") or
        std.mem.startsWith(u8, vis_line, "  cache_") or
        std.mem.startsWith(u8, vis_line, "  branch_");
}

fn scanTableSeparatorAlignment(out: []const u8, layout: TableLayout, check_zero_delta_order: bool) !void {
    const expect_mean_sep = layout.meanSepVis();
    const expect_min_sep = layout.minSepVis();
    const expect_outlier_end = layout.outlierEndVis();
    var line_start: usize = 0;
    while (line_start < out.len) {
        const line_end = std.mem.indexOfScalarPos(u8, out, line_start, '\n') orelse out.len;
        const line = out[line_start..line_end];
        var plain_buf: [256]u8 = undefined;
        const vis_line = stripAnsiForTest(line, &plain_buf);
        if (std.mem.startsWith(u8, vis_line, "  measurement")) {
            try std.testing.expectEqual(expect_mean_sep, visibleIndexOfUtf8(line, sep_mean));
            try std.testing.expectEqual(expect_min_sep, visibleIndexOfUtf8(line, sep_minmax));
            try std.testing.expectEqual(expect_outlier_end, visibleIndexOfUtf8(line, "outliers").? + "outliers".len);
        }
        if (isTableDataRow(vis_line)) {
            if (check_zero_delta_order and std.mem.startsWith(u8, vis_line, "  wall_time")) {
                try std.testing.expect(std.mem.indexOf(u8, vis_line, "-  0.0%") == null);
                const delta_pct = std.mem.indexOf(u8, vis_line, "  0%  ") orelse unreachable;
                const outlier_pct = std.mem.indexOf(u8, vis_line, "(0%)") orelse unreachable;
                try std.testing.expect(delta_pct > outlier_pct);
            }
            try std.testing.expectEqual(expect_mean_sep, visibleIndexOfUtf8(line, sep_mean));
            try std.testing.expectEqual(expect_min_sep, visibleIndexOfUtf8(line, sep_minmax));
            if (visibleIndexOfUtf8(line, "(0%)")) |at| try std.testing.expectEqual(expect_outlier_end, at + "(0%)".len);
        }
        if (line_end == out.len) break;
        line_start = line_end + 1;
    }
}

fn scanSingleSpaceBeforeSep(out: []const u8, sep: []const u8, sep_vis: usize) !void {
    std.debug.assert(sep.len > 0 and sep[0] == ' ');
    var line_start: usize = 0;
    while (line_start < out.len) {
        const line_end = std.mem.indexOfScalarPos(u8, out, line_start, '\n') orelse out.len;
        const line = out[line_start..line_end];
        var plain_buf: [256]u8 = undefined;
        const vis_line = stripAnsiForTest(line, &plain_buf);
        if (isTableDataRow(vis_line)) {
            const sep_at = visibleIndexOfUtf8(line, sep) orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(sep_vis, sep_at);
            if (sep_at > 0) {
                var vis: usize = 0;
                var i: usize = 0;
                while (i < line.len and vis < sep_at) advanceVisibleColumn(line, &i, &vis);
                try std.testing.expect(vis == sep_at);
                try std.testing.expect(i > 0 and line[i - 1] != ' ');
            }
        }
        if (line_end == out.len) break;
        line_start = line_end + 1;
    }
}

fn scanTableInvariants(out: []const u8, layout: TableLayout, check_zero_delta_order: bool) !void {
    try scanTableSeparatorAlignment(out, layout, check_zero_delta_order);
    try scanSingleSpaceBeforeSep(out, sep_mean, layout.meanSepVis());
    try scanSingleSpaceBeforeSep(out, sep_minmax, layout.minSepVis());
}

const TableAlignmentCase = enum { mixed_units, zero_delta };

fn tableAlignmentInvariantsTest(mode: Io.Terminal.Mode, case: TableAlignmentCase) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const term = Io.Terminal{ .writer = &w, .mode = mode };
    const f = TableFixtures;

    switch (case) {
        .mixed_units => {
            const measurements = tableFixtureMeasurements(f.wall);
            const layout = TableLayout.compute(measurements, null, true, true, true);
            const cell: ChangeCell = .{ .first = .zero };
            try TableLayout.printHeader(&w, term, layout, true);
            try printMeasurement(term, layout, f.wall, "wall_time", cell);
            try printMeasurement(term, layout, f.rss, "peak_rss", cell);
            try printMeasurement(term, layout, f.faults, "minor_faults", cell);
            try printMeasurement(term, layout, f.cycles, "cpu_cycles", cell);
            try scanTableInvariants(w.buffered(), layout, false);
        },
        .zero_delta => {
            const compare = Command.Measurements{
                .wall_time = f.wall,
                .cpu_time = f.wall,
                .peak_rss = f.zero_delta_rss,
                .minor_faults = f.faults,
                .major_faults = f.wall,
                .cpu_cycles = f.wall,
                .instructions = f.wall,
                .cache_references = f.wall,
                .cache_misses = f.wall,
                .branch_misses = f.wall,
            };
            const changes = changesFill(changeForTest(0, -0.01, 0.01));
            const layout = TableLayout.compute(compare, changes, true, true, true);
            const cell: ChangeCell = .{ .later = changes.wall_time };
            try TableLayout.printHeader(&w, term, layout, true);
            try printMeasurement(term, layout, compare.wall_time, "wall_time", cell);
            try printMeasurement(term, layout, compare.peak_rss, "peak_rss", cell);
            try printMeasurement(term, layout, compare.minor_faults, "minor_faults", cell);
            try scanTableInvariants(w.buffered(), layout, true);
        },
    }
}

test "[unit] - [JSON v1]: keeps the exact schema, fields, and raw units" {
    const json_cases = [_]struct { arg: []const u8, want: ?[]const u8 }{
        .{ .arg = "--json=out.json", .want = "out.json" },
        .{ .arg = "--json=", .want = default_json_output_path },
        .{ .arg = "--json", .want = null },
    };
    for (json_cases) |c| {
        const got = jsonPathFromEqualsArg(c.arg);
        if (c.want) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }

    var buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const wall = testMeasurement(.nanoseconds);
    const count = testMeasurement(.count);
    const measurements = measurementsFromParts(wall, testMeasurement(.bytes), count);
    var commands = [_]Command{.{
        .raw_cmd = "/bin/true",
        .argv = &.{"/bin/true"},
        .measurements = measurements,
        .sample_count = 5,
        .failed_sample_count = 2,
    }};
    var config = JsonRunConfig{
        .duration_ms = 500,
        .min_samples = 2,
        .max_samples = help.max_samples_cap,
        .max_samples_requested = 50_000,
        .warmup = 1,
        .allow_failures = false,
    };

    try printJsonOutput(&w, &commands, config);

    const JsonMeasurementV1 = struct {
        mean: f64,
        std_dev: f64,
        min: u64,
        max: u64,
        median: u64,
        q1: u64,
        q3: u64,
        outlier_count: u64,
        sample_count: u64,
        unit: []const u8,
    };
    const JsonResultV1 = struct {
        command: []const u8,
        sample_count: usize,
        failed_sample_count: u64,
        argv: []const []const u8,
        wall_time: JsonMeasurementV1,
        cpu_time: JsonMeasurementV1,
        peak_rss: JsonMeasurementV1,
        minor_faults: JsonMeasurementV1,
        major_faults: JsonMeasurementV1,
        cpu_cycles: JsonMeasurementV1,
        instructions: JsonMeasurementV1,
        cache_references: JsonMeasurementV1,
        cache_misses: JsonMeasurementV1,
        branch_misses: JsonMeasurementV1,
        ratios: struct { instructions_per_cycle: ?f64, cache_misses_per_reference: ?f64 },
        compared_to_first: ?struct {},
    };
    const Parsed = struct {
        schema_version: u32,
        zebrac_version: []const u8,
        config: struct {
            duration_ms: u64,
            min_samples: u64,
            max_samples: u64,
            max_samples_cap: u64,
            max_samples_requested: ?u64,
            warmup: usize,
            allow_failures: bool,
            input: ?[]const u8,
            prepare: ?[]const u8,
        },
        results: []JsonResultV1,
    };
    const parsed = try std.json.parseFromSlice(Parsed, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();

    try std.testing.expectEqual(json_schema_version, parsed.value.schema_version);
    try std.testing.expectEqualStrings(help.version, parsed.value.zebrac_version);
    try std.testing.expectEqual(@as(u64, 500), parsed.value.config.duration_ms);
    try std.testing.expectEqual(@as(u64, 2), parsed.value.config.min_samples);
    try std.testing.expectEqual(help.max_samples_cap, parsed.value.config.max_samples);
    try std.testing.expectEqual(help.max_samples_cap, parsed.value.config.max_samples_cap);
    try std.testing.expectEqual(@as(?u64, 50_000), parsed.value.config.max_samples_requested);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.config.warmup);
    try std.testing.expect(!parsed.value.config.allow_failures);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.results.len);
    const result = parsed.value.results[0];
    try std.testing.expectEqualStrings("/bin/true", result.command);
    try std.testing.expectEqual(@as(usize, 5), result.sample_count);
    try std.testing.expectEqual(@as(u64, 2), result.failed_sample_count);
    try std.testing.expectEqual(@as(usize, 1), result.argv.len);
    try std.testing.expectEqualStrings("/bin/true", result.argv[0]);
    inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
        const measurement = @field(result, field);
        try std.testing.expectEqual(@as(f64, 2), measurement.mean);
        try std.testing.expectEqual(@as(f64, 0), measurement.std_dev);
        try std.testing.expectEqual(@as(u64, 1), measurement.min);
        try std.testing.expectEqual(@as(u64, 3), measurement.max);
        try std.testing.expectEqual(@as(u64, 2), measurement.median);
        try std.testing.expectEqual(@as(u64, 1), measurement.q1);
        try std.testing.expectEqual(@as(u64, 3), measurement.q3);
        try std.testing.expectEqual(@as(u64, 0), measurement.outlier_count);
        try std.testing.expectEqual(@as(u64, 2), measurement.sample_count);
        try std.testing.expectEqualStrings(
            @tagName(measurementFieldMeta(field).unit),
            measurement.unit,
        );
    }

    try std.testing.expectEqual(@as(?f64, 1), result.ratios.instructions_per_cycle);
    try std.testing.expectEqual(@as(?f64, 1), result.ratios.cache_misses_per_reference);
    try std.testing.expect(result.compared_to_first == null);

    config.max_samples_requested = null;
    w = .fixed(&buf);
    try printJsonOutput(&w, &commands, config);
    const unclamped = try std.json.parseFromSlice(Parsed, std.testing.allocator, w.buffered(), .{});
    defer unclamped.deinit();
    try std.testing.expectEqual(@as(?u64, null), unclamped.value.config.max_samples_requested);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"max_samples_requested\": null") != null);
}

test "[unit] - [JSON comparison]: writes each change with its range, and null where the table shows n/a" {
    const cases = [_]struct { changes: ?Command.Changes, want: []const u8 }{
        .{ .changes = null, .want = "null" },
        .{
            .changes = .{ .wall_time = changeForTest(-0.5, -0.625, 0.25), .peak_rss = .{ .center = 2, .range = null } },
            .want = "{\"wall_time\":{\"change\":-0.5,\"low\":-0.625,\"high\":0.25},\"cpu_time\":null," ++
                "\"peak_rss\":{\"change\":2,\"low\":null,\"high\":null}," ++
                "\"minor_faults\":null,\"major_faults\":null,\"cpu_cycles\":null,\"instructions\":null," ++
                "\"cache_references\":null,\"cache_misses\":null,\"branch_misses\":null}",
        },
    };
    for (cases) |c| {
        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        var s = std.json.Stringify{ .writer = &w, .options = .{} };
        try writeJsonChanges(&s, c.changes);
        try std.testing.expectEqualStrings(c.want, w.buffered());
    }
}

test "[integration] - [JSON v1]: preserves parsed UTF-8, quoting, and empty arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw = "/bin/true 'caf\xc3\xa9' \"two words\" '' '\"quoted\"' 'line\tbreak\nnext'";
    const expected_argv = [_][]const u8{ "/bin/true", "caf\xc3\xa9", "two words", "", "\"quoted\"", "line\tbreak\nnext" };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv_parse.parseCommandLine(arena.allocator(), &argv, raw);
    try std.testing.expectEqual(expected_argv.len, argv.items.len);
    for (argv.items, expected_argv) |actual, expected| try std.testing.expectEqualStrings(expected, actual);

    var commands = [_]Command{.{
        .raw_cmd = raw,
        .argv = argv.items,
        .measurements = measurementsFromParts(testMeasurement(.nanoseconds), testMeasurement(.bytes), testMeasurement(.count)),
        .sample_count = 2,
        .failed_sample_count = 0,
    }};
    var buffer: [8192]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    try printJsonOutput(&writer, &commands, .{
        .duration_ms = 0,
        .min_samples = 2,
        .max_samples = 2,
        .max_samples_requested = null,
        .warmup = 0,
        .allow_failures = false,
    });
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("results").?.array.items[0].object;
    try std.testing.expectEqualStrings(raw, result.get("command").?.string);
    const json_argv = result.get("argv").?.array.items;
    try std.testing.expectEqual(expected_argv.len, json_argv.len);
    for (json_argv, expected_argv) |actual, expected| try std.testing.expectEqualStrings(expected, actual.string);
}

test "[unit] - [JSON samples]: writes one entry per round and leaves the summary file unchanged" {
    var first_samples: [3]Sample = undefined;
    var second_samples: [3]Sample = undefined;
    for (&first_samples, &second_samples, 0..) |*first, *second, round| {
        first.* = sampleWith("wall_time", 10 + round);
        second.* = sampleWith("peak_rss", 4096 * (round + 1));
    }
    second_samples[1].exit_code = 7;
    const summary = measurementsFill(testMeasurement(.count));
    var commands = [_]Command{
        .{ .raw_cmd = "a", .argv = &.{"a"}, .measurements = summary, .samples = &first_samples, .sample_count = 3, .failed_sample_count = 0 },
        .{ .raw_cmd = "b", .argv = &.{"b"}, .measurements = summary, .samples = &second_samples, .sample_count = 3, .failed_sample_count = 1 },
    };
    var config = JsonRunConfig{
        .duration_ms = 0,
        .min_samples = 3,
        .max_samples = 3,
        .max_samples_requested = null,
        .warmup = 0,
        .allow_failures = true,
    };
    var plain_buffer: [16 * 1024]u8 = undefined;
    var plain = Io.Writer.fixed(&plain_buffer);
    try printJsonOutput(&plain, &commands, config);
    try std.testing.expect(std.mem.find(u8, plain.buffered(), "\"samples\"") == null);
    try std.testing.expect(std.mem.find(u8, plain.buffered(), "\"collection\"") == null);

    config.samples_stopped_by = .max_samples;
    var full_buffer: [16 * 1024]u8 = undefined;
    var full = Io.Writer.fixed(&full_buffer);
    try printJsonOutput(&full, &commands, config);
    const text = full.buffered();
    for ([_][]const u8{
        \\  "collection": {
        \\    "rounds": 3,
        \\    "stopped_by": "max_samples"
        \\  },
        ,
        \\      "samples": {
        \\        "position": [1,2,1],
        \\        "exit_code": [0,0,0],
        \\        "wall_time": [10,11,12],
        \\        "cpu_time": [0,0,0],
        \\        "peak_rss": [0,0,0],
        ,
        \\        "position": [2,1,2],
        \\        "exit_code": [0,7,0],
        \\        "wall_time": [0,0,0],
        \\        "cpu_time": [0,0,0],
        \\        "peak_rss": [4096,8192,12288],
        ,
        \\        "branch_misses": [0,0,0]
        \\      }
        \\    }
        \\  ]
        \\}
    }) |part| {
        errdefer std.debug.print("missing:\n{s}\n", .{part});
        try std.testing.expect(std.mem.find(u8, text, part) != null);
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    parsed.deinit();
}

test "[failure] - [JSON v1]: finds the first command whose text is not UTF-8" {
    const cases = [_]struct { commands: []const []const u8, want: ?usize }{
        .{ .commands = &.{ "/bin/true", "/bin/true 'caf\xc3\xa9'" }, .want = null },
        .{ .commands = &.{ "/bin/true", "/bin/true \xff" }, .want = 1 },
        .{ .commands = &.{ "/bin/\xc3", "/bin/true \xff" }, .want = 0 },
        .{ .commands = &.{"/bin/true \xc3''\xa9"}, .want = 0 },
        .{ .commands = &.{"/bin/true \xc0\xaf"}, .want = 0 },
        .{ .commands = &.{"/bin/true \xed\xa0\x80"}, .want = 0 },
    };
    for (cases) |case| {
        var commands: [2]Command = undefined;
        for (case.commands, commands[0..case.commands.len]) |raw, *command| {
            command.* = .{
                .raw_cmd = raw,
                .argv = &.{},
                .measurements = undefined,
                .failed_sample_count = 0,
            };
        }
        try std.testing.expectEqual(
            case.want,
            firstCommandWithoutJsonText(commands[0..case.commands.len]),
        );
    }
}

test "[property] - [JSON v1]: UTF-8 command text parses into UTF-8 arguments" {
    const commands = [_][]const u8{
        "/bin/true caf\xc3\xa9",
        "/bin/true \\\xc3\xa9 '\xe2\x82\xac'\"\xf0\x9f\x98\x80\"",
        "'\xc3\xa9\\' \"a'\xc3\xbc\" ''",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (commands) |raw| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(raw));
        var argv: std.ArrayList([]const u8) = .empty;
        try argv_parse.parseCommandLine(arena.allocator(), &argv, raw);
        for (argv.items) |arg| try std.testing.expect(std.unicode.utf8ValidateSlice(arg));
    }
}

test "[failure] - [JSON output]: stops on a failed write and explains file errors" {
    const measurement = testMeasurement(.count);
    var commands = [_]Command{.{
        .raw_cmd = "/bin/true",
        .argv = &.{"/bin/true"},
        .measurements = measurementsFill(measurement),
        .sample_count = 2,
        .failed_sample_count = 0,
    }};
    const config = JsonRunConfig{
        .duration_ms = 0,
        .min_samples = 2,
        .max_samples = 2,
        .max_samples_requested = null,
        .warmup = 0,
        .allow_failures = false,
    };
    var failing: Io.Writer = .failing;

    try std.testing.expectError(error.WriteFailed, printJsonOutput(&failing, &commands, config));
    try std.testing.expectEqualStrings("no space left on the device", jsonFileErrorMessage(error.NoSpaceLeft));
    try std.testing.expectEqualStrings("access denied", jsonFileErrorMessage(error.AccessDenied));
    try std.testing.expectEqualStrings("the write failed", jsonFileErrorMessage(error.WriteFailed));
}

test "[integration] - [JSON path]: finds a destination that cannot work" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "folder", .default_dir);
    try tmp.dir.symLink(io, "folder", "folder-link", .{});
    const file = try tmp.dir.createFile(io, "file", .{});
    file.close(io);

    for ([_][]const u8{ "new.json", "file", "folder/new.json", "folder-link/new.json", "folder-link" }) |path| {
        try checkJsonDestination(io, tmp.dir, path);
    }
    const refused = [_]struct { path: []const u8, want: anyerror }{
        .{ .path = "", .want = error.FileNotFound },
        .{ .path = "folder", .want = error.IsDir },
        .{ .path = "folder/", .want = error.IsDir },
        .{ .path = "missing/", .want = error.IsDir },
        .{ .path = "missing/new.json", .want = error.FileNotFound },
        .{ .path = "file/new.json", .want = error.NotDir },
    };
    for (refused) |case| {
        try std.testing.expectError(case.want, checkJsonDestination(io, tmp.dir, case.path));
    }
}

test "[integration] - [JSON path]: recognizes a program that the output would replace" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const files = [_]struct { name: []const u8, text: []const u8, mode: std.posix.mode_t, want: bool }{
        .{ .name = "script", .text = "#!/bin/sh\n", .mode = 0o755, .want = true },
        .{ .name = "binary", .text = "\x7fELF", .mode = 0o700, .want = true },
        .{ .name = "group-only", .text = "#!/bin/sh\n", .mode = 0o610, .want = true },
        .{ .name = "unreadable", .text = "#!/bin/sh\n", .mode = 0o111, .want = true },
        .{ .name = "empty", .text = "", .mode = 0o755, .want = true },
        .{ .name = "earlier-result", .text = "{\n}\n", .mode = 0o777, .want = false },
        .{ .name = "notes", .text = "#!/bin/sh\n", .mode = 0o644, .want = false },
    };
    for (files) |entry| {
        const file = try tmp.dir.createFile(io, entry.name, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, entry.text);
        try file.setPermissions(io, .fromMode(entry.mode));
        try std.testing.expectEqual(entry.want, replacesProgram(io, tmp.dir, entry.name));
    }
    try tmp.dir.symLink(io, "script", "link", .{});
    try std.testing.expect(replacesProgram(io, tmp.dir, "link"));
    try std.testing.expect(!replacesProgram(io, tmp.dir, "missing"));
    try std.testing.expect(!replacesProgram(io, tmp.dir, "."));
}

test "[unit] - [outlier note]: requires the configured rate and metric count" {
    var buf: [32]u8 = undefined;
    var meas = testMeasurement(.count);
    meas.outlier_count = 2;
    meas.sample_count = 10;
    try std.testing.expectEqualStrings("(20%)", outlierShareText(&buf, meas));
    meas.sample_count = 5;
    meas.outlier_count = 1;
    try std.testing.expect(!meas.hasManyOutliers());
    meas.sample_count = 21;
    meas.outlier_count = 2;
    try std.testing.expect(!meas.hasManyOutliers());
    meas.sample_count = 20;
    try std.testing.expect(meas.hasManyOutliers());
    const all_high = measurementsFill(meas);
    try std.testing.expect(measurementsTriggerOutlierNote(all_high));

    meas.outlier_count = 0;
    try std.testing.expect(!meas.hasManyOutliers());

    const single_at_threshold = commandWithOnlyWallOutlierPct(20, 2);
    try std.testing.expect(single_at_threshold.measurements.wall_time.hasManyOutliers());
    try std.testing.expect(!measurementsTriggerOutlierNote(single_at_threshold.measurements));
    try std.testing.expect(!anyCommandTriggersOutlierNote(&.{single_at_threshold}));

    const single_high_rate = commandWithOnlyWallOutlierPct(10, 2);
    try std.testing.expect(single_high_rate.measurements.wall_time.hasManyOutliers());
    try std.testing.expect(!measurementsTriggerOutlierNote(single_high_rate.measurements));

    var wall = testMeasurement(.nanoseconds);
    wall.sample_count = 20;
    wall.outlier_count = 2;
    var rss = testMeasurement(.bytes);
    rss.sample_count = 20;
    rss.outlier_count = 2;
    const two_at_threshold = measurementsFromParts(wall, rss, testMeasurement(.count));
    try std.testing.expect(measurementsTriggerOutlierNote(two_at_threshold));

    wall.outlier_count = 4;
    rss.outlier_count = 4;
    const two_high = measurementsFromParts(wall, rss, testMeasurement(.count));
    try std.testing.expect(measurementsTriggerOutlierNote(two_high));
    try std.testing.expect(anyCommandTriggersOutlierNote(&.{
        .{
            .raw_cmd = "cmd",
            .argv = &.{},
            .measurements = two_high,
            .sample_count = 10,
            .failed_sample_count = 0,
        },
    }));
}

test "[unit] - [one-sample note]: applies only when every command has one sample" {
    const one = commandWithOnlyWallOutlierPct(1, 0);
    const two = commandWithOnlyWallOutlierPct(2, 0);
    try std.testing.expect(everyCommandHasOneSample(&.{one}));
    try std.testing.expect(everyCommandHasOneSample(&.{ one, one, one }));
    try std.testing.expect(!everyCommandHasOneSample(&.{two}));
    try std.testing.expect(!everyCommandHasOneSample(&.{ one, two }));
    try std.testing.expect(!everyCommandHasOneSample(&.{}));
}

test "[unit] - [stderr capture]: keeps a bounded prefix and truncation state" {
    var storage: [8]u8 = undefined;
    var buf: StderrCaptureBuf = .{ .storage = &storage };

    buf.append("abc");
    try std.testing.expectEqual(@as(usize, 3), buf.len);
    buf.append("defghij");
    try std.testing.expect(buf.truncated);
    try std.testing.expectEqualStrings("abcdefgh", buf.view().bytes);
    buf.append("zzz");
    try std.testing.expectEqual(@as(usize, 8), buf.len);

    buf.reset();
    try std.testing.expectEqual(@as(usize, 0), buf.len);
    try std.testing.expect(!buf.truncated);
}

test "[edge] - [collection mapping]: checks size and cleans up failed setup" {
    const page_size = std.heap.pageSize();
    try std.testing.expectEqual(page_size, try DontForkMapping.roundedLength(1));
    try std.testing.expectEqual(page_size, try DontForkMapping.roundedLength(page_size));
    try std.testing.expectEqual(page_size * 2, try DontForkMapping.roundedLength(page_size + 1));
    try std.testing.expectError(error.EmptyMapping, DontForkMapping.roundedLength(0));
    try std.testing.expectError(
        error.MappingSizeOverflow,
        DontForkMapping.roundedLength(std.math.maxInt(usize)),
    );
    try std.testing.expectError(
        error.CollectionSizeOverflow,
        CollectionStorage.checkedBytes(std.math.maxInt(usize), 2),
    );

    var map_failure = struct {
        map_calls: usize = 0,
        advise_calls: usize = 0,
        unmap_calls: usize = 0,

        fn map(self: *@This(), _: usize) error{OutOfMemory}![]align(std.heap.page_size_min) u8 {
            self.map_calls += 1;
            return error.OutOfMemory;
        }

        fn advise(self: *@This(), _: []align(std.heap.page_size_min) u8) !void {
            self.advise_calls += 1;
        }

        fn unmap(self: *@This(), _: []align(std.heap.page_size_min) u8) void {
            self.unmap_calls += 1;
        }
    }{};
    try std.testing.expectError(
        error.OutOfMemory,
        DontForkMapping.initWith(
            1,
            &map_failure,
            @TypeOf(map_failure).map,
            @TypeOf(map_failure).advise,
            @TypeOf(map_failure).unmap,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), map_failure.map_calls);
    try std.testing.expectEqual(@as(usize, 0), map_failure.advise_calls);
    try std.testing.expectEqual(@as(usize, 0), map_failure.unmap_calls);

    var advice_failure = struct {
        backing: [std.heap.page_size_max]u8 align(std.heap.page_size_min) = undefined,
        map_calls: usize = 0,
        advise_calls: usize = 0,
        unmap_calls: usize = 0,

        fn map(self: *@This(), len: usize) ![]align(std.heap.page_size_min) u8 {
            self.map_calls += 1;
            return self.backing[0..len];
        }

        fn advise(self: *@This(), _: []align(std.heap.page_size_min) u8) error{InvalidSyscall}!void {
            self.advise_calls += 1;
            return error.InvalidSyscall;
        }

        fn unmap(self: *@This(), _: []align(std.heap.page_size_min) u8) void {
            self.unmap_calls += 1;
        }
    }{};
    try std.testing.expectError(
        error.InvalidSyscall,
        DontForkMapping.initWith(
            1,
            &advice_failure,
            @TypeOf(advice_failure).map,
            @TypeOf(advice_failure).advise,
            @TypeOf(advice_failure).unmap,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), advice_failure.map_calls);
    try std.testing.expectEqual(@as(usize, 1), advice_failure.advise_calls);
    try std.testing.expectEqual(@as(usize, 1), advice_failure.unmap_calls);
}

test "[integration] - [collection mapping]: touched pages are absent after fork" {
    var mapping = try DontForkMapping.init(std.heap.pageSize());
    defer mapping.deinit();
    @memset(mapping.memory, 0xA5);

    const fork_result = std.os.linux.fork();
    switch (std.os.linux.errno(fork_result)) {
        .SUCCESS => {},
        else => return error.ForkFailed,
    }
    if (fork_result == 0) {
        var resident: [1]u8 = undefined;
        const result = std.os.linux.mincore(mapping.memory.ptr, mapping.memory.len, &resident);
        const exit_code: i32 = if (std.os.linux.errno(result) == .NOMEM) 0 else 1;
        std.os.linux.exit(exit_code);
    }

    var status: u32 = undefined;
    const waited = std.os.linux.waitpid(@intCast(fork_result), @ptrCast(&status), 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(waited));
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
}

test "[unit] - [collection storage]: gives each command separate sample and stderr space" {
    var storage = try CollectionStorage.init(3, 5, true);
    defer storage.deinit();

    const first_samples = storage.samplesFor(0);
    const third_samples = storage.samplesFor(2);
    try std.testing.expectEqual(@as(usize, 5), first_samples.len);
    try std.testing.expectEqual(@as(usize, 5), third_samples.len);
    try std.testing.expect(@intFromPtr(first_samples.ptr) != @intFromPtr(third_samples.ptr));

    var buffers = storage.failureBuffersFor(1);
    buffers.first.append("first");
    buffers.second.append("second");
    try std.testing.expectEqualStrings("first", buffers.first.view().bytes);
    try std.testing.expectEqualStrings("second", buffers.second.view().bytes);
    try std.testing.expect(@intFromPtr(buffers.first.storage.ptr) != @intFromPtr(buffers.second.storage.ptr));
}

test "[unit] - [perf counters]: validates setup, reads, and schedule times" {
    try std.testing.expectError(error.BadLeaderFd, resetPerfGroupBeforeSample(-1));
    try std.testing.expectError(error.BadLeaderFd, disablePerfGroupAfterSample(-1));

    const leader = perfEventAttrForGroupMember(PERF.COUNT.HW.CPU_CYCLES, true);
    const child = perfEventAttrForGroupMember(PERF.COUNT.HW.INSTRUCTIONS, false);
    const expected_read_format = perf_read_total_time_enabled | perf_read_total_time_running;
    try std.testing.expectEqual(expected_read_format, leader.read_format);
    try std.testing.expectEqual(expected_read_format, child.read_format);
    try std.testing.expect(leader.flags.disabled);
    try std.testing.expect(!child.flags.disabled);

    try withPipe(struct {
        fn disableOnPipe(fd: fd_t) !void {
            try std.testing.expectError(error.DisableAfterSpawnFailed, disablePerfGroupAfterSample(fd));
        }
    }.disableOnPipe);
    try withPipe(struct {
        fn resetOnPipe(fd: fd_t) !void {
            try std.testing.expectError(error.DisableBeforeSpawnFailed, resetPerfGroupBeforeSample(fd));
        }
    }.resetOnPipe);

    const limit_cases = [_]struct { max_samples: u64, want: u32 }{
        .{ .max_samples = 5, .want = perf_ioctl_skip_limit_min },
        .{ .max_samples = 20, .want = 40 },
        .{ .max_samples = 10_000, .want = perf_ioctl_skip_limit_max },
    };
    for (limit_cases) |c| try std.testing.expectEqual(c.want, perfIoctlSkipLimit(c.max_samples));

    var pipefd: [2]i32 = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&pipefd)));
    _ = std.os.linux.close(pipefd[1]);
    defer _ = std.os.linux.close(pipefd[0]);
    try std.testing.expectError(error.ShortPerfRead, readPerfFd(pipefd[0]));
    var short_fds: [perf_measurements.len]fd_t = @splat(-1);
    short_fds[0] = pipefd[0];
    switch (readSamplePerfCounters(&short_fds, .full)) {
        .failure => |failure| {
            try std.testing.expectEqual(@as(usize, 0), failure.counter_index);
            switch (failure.reason) {
                .read => |err| try std.testing.expectEqual(error.ShortPerfRead, err),
                .schedule => return error.TestUnexpectedResult,
            }
        },
        .values => return error.TestUnexpectedResult,
    }

    var value_pipe: [2]i32 = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&value_pipe)));
    defer {
        _ = std.os.linux.close(value_pipe[0]);
        _ = std.os.linux.close(value_pipe[1]);
    }
    const expected = PerfCounterRead{
        .value = 0xFEED_BEEF_0123_4567,
        .time_enabled = 1234,
        .time_running = 1234,
    };
    const expected_bytes = std.mem.asBytes(&expected);
    try std.testing.expectEqual(
        @sizeOf(PerfCounterRead),
        std.os.linux.write(value_pipe[1], expected_bytes.ptr, expected_bytes.len),
    );
    try std.testing.expectEqual(expected, try readPerfFd(value_pipe[0]));
    try std.testing.expectEqual(expected.value, try perfCounterValue(expected));
    try std.testing.expectError(error.NotScheduled, perfCounterValue(.{
        .value = 10,
        .time_enabled = 100,
        .time_running = 0,
    }));
    try std.testing.expectError(error.Multiplexed, perfCounterValue(.{
        .value = 10,
        .time_enabled = 100,
        .time_running = 90,
    }));

    const not_scheduled = PerfCounterRead{
        .value = 10,
        .time_enabled = 100,
        .time_running = 0,
    };
    const not_scheduled_bytes = std.mem.asBytes(&not_scheduled);
    try std.testing.expectEqual(
        @sizeOf(PerfCounterRead),
        std.os.linux.write(value_pipe[1], not_scheduled_bytes.ptr, not_scheduled_bytes.len),
    );
    var schedule_fds: [perf_measurements.len]fd_t = @splat(-1);
    schedule_fds[0] = value_pipe[0];
    switch (readSamplePerfCounters(&schedule_fds, .full)) {
        .failure => |failure| {
            try std.testing.expectEqual(@as(usize, 0), failure.counter_index);
            switch (failure.reason) {
                .schedule => |timing| {
                    try std.testing.expectEqual(@as(u64, 100), timing.time_enabled);
                    try std.testing.expectEqual(@as(u64, 0), timing.time_running);
                },
                .read => return error.TestUnexpectedResult,
            }
        },
        .values => return error.TestUnexpectedResult,
    }
}

test "[regression] - [perf setup warnings]: keeps an earlier command warning when a later command stops" {
    const commands = [_]Command{
        .{
            .raw_cmd = "first command",
            .argv = &.{},
            .measurements = undefined,
            .sample_count = 1,
            .failed_sample_count = 0,
            .perf_setup_skip_count = 1,
            .perf_setup_first_error = error.ResetFailed,
        },
        .{
            .raw_cmd = "second command",
            .argv = &.{},
            .measurements = undefined,
            .failed_sample_count = 0,
            .perf_setup_skip_count = 2,
            .perf_setup_first_error = error.DisableBeforeSpawnFailed,
        },
    };
    var output_buf: [512]u8 = undefined;
    var output = Io.Writer.fixed(&output_buf);

    try writePerfSetupFailuresExcept(&output, &commands, null);

    try std.testing.expectEqualStrings(
        \\note: 1 earlier measurement setup attempt for 'first command' failed before target start: PERF_EVENT_IOC.RESET failed
        \\note: 2 earlier measurement setup attempts for 'second command' failed before target start: PERF_EVENT_IOC.DISABLE failed
        \\
    , output.buffered());

    output.end = 0;
    try writePerfSetupFailuresExcept(&output, &commands, 1);
    try std.testing.expectEqualStrings(
        \\note: 1 earlier measurement setup attempt for 'first command' failed before target start: PERF_EVENT_IOC.RESET failed
        \\
    , output.buffered());
}

test "[failure] - [measured sample decision]: target result wins over a perf-disable failure" {
    var pipefd: [2]fd_t = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&pipefd)));
    defer {
        _ = std.os.linux.close(pipefd[0]);
        _ = std.os.linux.close(pipefd[1]);
    }
    var fds: [perf_measurements.len]fd_t = @splat(-1);
    fds[0] = pipefd[0];
    const perf_disable_failure = finishSampleMeasurement(
        .fromNanoseconds(1),
        .{},
        &fds,
        .full,
    );
    switch (perf_disable_failure) {
        .failure => |failure| switch (failure) {
            .perf_disable => |err| try std.testing.expectEqual(
                error.DisableAfterSpawnFailed,
                err,
            ),
            else => return error.TestUnexpectedResult,
        },
        .sample => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqual(
        MeasuredSampleDecision.rejected_exit,
        decideMeasuredSample(.{ .exited = 7 }, false, perf_disable_failure),
    );
    try std.testing.expectEqual(
        MeasuredSampleDecision.rejected_termination,
        decideMeasuredSample(.{ .signal = .TERM }, true, perf_disable_failure),
    );
    try std.testing.expectEqual(
        MeasuredSampleDecision.measurement_failed,
        decideMeasuredSample(.{ .exited = 0 }, false, perf_disable_failure),
    );
    try std.testing.expectEqual(
        MeasuredSampleDecision.measurement_failed,
        decideMeasuredSample(.{ .exited = 7 }, true, perf_disable_failure),
    );

    const complete: SampleMeasurementResult = .{ .sample = std.mem.zeroes(Sample) };
    try std.testing.expectEqual(
        MeasuredSampleDecision.accepted,
        decideMeasuredSample(.{ .exited = 0 }, false, complete),
    );
    try std.testing.expectEqual(
        MeasuredSampleDecision.accepted_failure,
        decideMeasuredSample(.{ .exited = 7 }, true, complete),
    );
}

test "[failure] - [resource use]: missing wait4 data is not a zero sample" {
    try std.testing.expectError(error.MissingResourceUsage, sampleResourceUsage(.{}));

    var ru: std.posix.rusage = std.mem.zeroes(std.posix.rusage);
    const zero_faults = try sampleResourceUsage(.{ .rusage = ru });
    try std.testing.expectEqual(@as(u64, 0), zero_faults.cpu_time);
    try std.testing.expectEqual(@as(u64, 0), zero_faults.peak_rss);
    try std.testing.expectEqual(@as(u64, 0), zero_faults.minor_faults);
    try std.testing.expectEqual(@as(u64, 0), zero_faults.major_faults);

    if (builtin.cpu.arch == .x86) {
        var x86_ru: X86KernelRusage = std.mem.zeroes(X86KernelRusage);
        x86_ru.utime = .{ .sec = 2, .usec = 3 };
        x86_ru.stime = .{ .sec = 1, .usec = 999_999 };
        x86_ru.maxrss = 4;
        x86_ru.minflt = 2;
        x86_ru.majflt = 1;
        @memcpy(
            std.mem.asBytes(&ru)[0..@sizeOf(X86KernelRusage)],
            std.mem.asBytes(&x86_ru),
        );
    } else {
        ru.utime = .{ .sec = 2, .usec = 3 };
        ru.stime = .{ .sec = 1, .usec = 999_999 };
        ru.maxrss = 4;
        ru.minflt = 2;
        ru.majflt = 1;
    }
    const nonzero = try sampleResourceUsage(.{ .rusage = ru });
    try std.testing.expectEqual(@as(u64, 4_000_002_000), nonzero.cpu_time);
    try std.testing.expectEqual(@as(u64, 4096), nonzero.peak_rss);
    try std.testing.expectEqual(@as(u64, 2), nonzero.minor_faults);
    try std.testing.expectEqual(@as(u64, 1), nonzero.major_faults);
}

fn kernelErrorForTest(errno: std.os.linux.E) usize {
    return @bitCast(-@as(isize, @intFromEnum(errno)));
}

test "[failure] - [missing counters]: names what is missing, why, and what helps" {
    var some: Counters = .full;
    some.unset(perf_measurements.len - 1);
    const blocked = "which is low enough; a container or security policy may block them\n";
    const cases = [_]struct { counters: Counters = .empty, errno: std.os.linux.E, level: ?i32 = 2, want: []const u8 }{
        .{ .errno = .ACCES, .level = 4, .want = "no CPU counters: permission denied\n  kernel.perf_event_paranoid is 4, and they need 2 or lower: sudo sysctl kernel.perf_event_paranoid=2\n" },
        .{ .errno = .PERM, .level = 2, .want = "no CPU counters: permission denied\n  kernel.perf_event_paranoid is 2, " ++ blocked },
        .{ .errno = .ACCES, .level = std.math.minInt(i32), .want = "no CPU counters: permission denied\n  kernel.perf_event_paranoid is -2147483648, " ++ blocked },
        .{ .errno = .ACCES, .level = null, .want = "no CPU counters: permission denied\n  they need kernel.perf_event_paranoid at 2 or lower, and a container or security policy can block them\n" },
        .{ .errno = .NOENT, .want = "no CPU counters: not supported on this CPU; virtual machines often hide them\n" },
        .{ .errno = .NOSYS, .want = "no CPU counters: this kernel has no perf_event_open\n" },
        .{ .counters = some, .errno = .INVAL, .want = "without cache_references: refused by the kernel; this CPU may not offer them, or not all at once\n" },
        .{ .counters = .{ .mask = 1 }, .errno = .INVAL, .want = "without instructions, cache_misses, branch_misses, cache_references: refused by the kernel; this CPU may not offer them, or not all at once\n" },
    };
    for (cases) |c| {
        var buf: [512]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try writeMissingCounters(&w, c.counters, c.errno, c.level);
        try std.testing.expectStringStartsWith(w.buffered(), "note:\n  ");
        try std.testing.expectEqualStrings(c.want, w.buffered()["note:\n  ".len..]);
    }
}

const FakeCountersForTest = struct {
    refusals: [perf_measurements.len]std.os.linux.E = @splat(.SUCCESS),
    room: usize = perf_measurements.len,
    group: usize = 0,

    fn open(self: *FakeCountersForTest, attr: *std.os.linux.perf_event_attr, group_fd: fd_t) usize {
        std.debug.assert(attr.flags.disabled == (group_fd == -1));
        if (group_fd == -1) self.group = 0;
        const refusal = for (perf_measurements, self.refusals) |measurement, refusal| {
            if (@intFromEnum(measurement.config) == attr.config) break refusal;
        } else unreachable;
        if (refusal != .SUCCESS) return kernelErrorForTest(refusal);
        if (self.group == self.room) return kernelErrorForTest(.INVAL);
        self.group += 1;
        return std.os.linux.open("/dev/null", .{ .CLOEXEC = true }, 0);
    }
};

test "[edge] - [missing counters]: keeps the most useful ones that fit, and stops for a passing problem" {
    const ok: std.os.linux.E = .SUCCESS;
    const cases = [_]struct { fake: FakeCountersForTest, names: []const []const u8, refusal: ?std.os.linux.E }{
        .{ .fake = .{}, .names = &.{ "cpu_cycles", "instructions", "cache_misses", "branch_misses", "cache_references" }, .refusal = null },
        .{ .fake = .{ .room = 3 }, .names = &.{ "cpu_cycles", "instructions", "cache_misses" }, .refusal = .INVAL },
        .{ .fake = .{ .refusals = .{ .NOENT, ok, ok, ok, ok }, .room = 2 }, .names = &.{ "instructions", "cache_misses" }, .refusal = .NOENT },
        .{ .fake = .{ .refusals = .{ ok, ok, .OPNOTSUPP, ok, ok } }, .names = &.{ "cpu_cycles", "instructions", "branch_misses", "cache_references" }, .refusal = .OPNOTSUPP },
        .{ .fake = .{ .refusals = @splat(.ACCES) }, .names = &.{}, .refusal = .ACCES },
    };
    for (cases) |c| {
        var fake = c.fake;
        const found = findCountersWith(&fake, FakeCountersForTest.open).found;
        try std.testing.expectEqual(c.refusal, if (found.refusal) |refusal| refusal.errno else null);
        try std.testing.expectEqual(c.names.len, found.counters.count());
        var fds: [perf_measurements.len]fd_t = @splat(-1);
        defer closePerfFds(&fds);
        try std.testing.expectEqual(@as(?PerfGroupOpenFailure, null), openPerfGroupWith(&fds, found.counters, &fake, FakeCountersForTest.open));
        for (perf_measurements, fds, 0..) |measurement, fd, i| {
            const wanted = for (c.names) |name| {
                if (std.mem.eql(u8, name, measurement.name)) break true;
            } else false;
            try std.testing.expectEqual(wanted, found.counters.isSet(i));
            try std.testing.expectEqual(wanted, fd != -1);
        }
    }
    var busy: FakeCountersForTest = .{ .refusals = .{ ok, .INVAL, .MFILE, ok, ok } };
    const failure = findCountersWith(&busy, FakeCountersForTest.open).failure;
    try std.testing.expectEqual(std.os.linux.E.MFILE, failure.errno);
    try std.testing.expectEqualStrings("cache_misses", perf_measurements[failure.counter_index].name);
}

test "[integration] - [missing counters]: a sample without counters keeps its time, memory, and faults" {
    var target: TargetForTest = try .init();
    defer target.deinit();
    const command = try target.command(&.{"true"});
    const measured = try runMeasuredSample(std.testing.io, &target.launcher, &command, null, null, .empty, null);
    const samples = [_]Sample{measured.measurement.sample};
    try std.testing.expectEqual(MeasuredSampleDecision.accepted, decideMeasuredSample(measured.term, false, measured.measurement));
    var values: [1]u64 = undefined;
    const m = summarizeSamples(&samples, &values, .empty);
    try std.testing.expect(m.wall_time.min > 0 and m.minor_faults.min > 0);
    try std.testing.expect(!measurementsTriggerOutlierNote(m));
    inline for (perf_measurements) |counter| {
        try std.testing.expectEqual(@as(?Measurement, null), @field(m, counter.name));
        try std.testing.expectEqual(@as(?Measurement, null), rowOf(m, counter.name, true));
    }
}

test "[failure] - [perf counters]: names a counter that ran in part, never ran, or was cut short" {
    const cases = [_]struct { reason: @FieldType(PerfReadFailure, "reason"), want: []const u8 }{
        .{
            .reason = .{ .schedule = .{ .time_enabled = 900, .time_running = 0 } },
            .want = "\nerror: perf counter 'instructions' never ran; the counters may not all fit on this CPU, or another perf tool may be using them\n",
        },
        .{
            .reason = .{ .schedule = .{ .time_enabled = std.math.maxInt(u64), .time_running = std.math.maxInt(u64) - 1 } },
            .want = "\nerror: perf counter 'instructions' ran for only 18446744073709551614 of 18446744073709551615 enabled ns; zebrac will not report an estimated count\n",
        },
        .{
            .reason = .{ .read = error.ShortPerfRead },
            .want = "\nerror: incomplete read from perf counter 'instructions' (expected 24 bytes)\nhint: perf counter was reset or closed before the value could be read; close other perf tools or try again\n",
        },
        .{
            .reason = .{ .read = error.InputOutput },
            .want = "\nerror: cannot read perf counter 'instructions': InputOutput\n",
        },
    };
    for (cases) |c| {
        var buf: [512]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try writePerfReadFailure(&w, .{ .counter_index = 1, .reason = c.reason });
        try std.testing.expectEqualStrings(c.want, w.buffered());
    }
}

test "[failure] - [perf group open]: closes earlier file descriptors after a later open fails" {
    var first_pipe: [2]fd_t = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&first_pipe)));
    defer closePerfFds(&first_pipe);

    var second_pipe: [2]fd_t = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.pipe(&second_pipe)));
    defer closePerfFds(&second_pipe);

    const first_opened_fd = first_pipe[0];
    const second_opened_fd = second_pipe[0];
    var fake = struct {
        fds: [perf_measurements.len]fd_t,
        next: usize = 0,
        fail_at: usize,

        fn open(
            self: *@This(),
            _: *std.os.linux.perf_event_attr,
            _: fd_t,
        ) usize {
            const i = self.next;
            self.next += 1;
            if (i == self.fail_at) return kernelErrorForTest(.NOENT);
            const fd = self.fds[i];
            self.fds[i] = -1;
            return @intCast(fd);
        }
    }{
        .fds = .{ first_pipe[0], second_pipe[0], -1, -1, -1 },
        .fail_at = 2,
    };
    first_pipe[0] = -1;
    second_pipe[0] = -1;
    defer closePerfFds(&fake.fds);

    var perf_fds: [perf_measurements.len]fd_t = @splat(-1);
    defer closePerfFds(&perf_fds);
    const failure = openPerfGroupWith(&perf_fds, .full, &fake, @TypeOf(fake).open).?;

    try std.testing.expectEqual(@as(usize, 2), failure.counter_index);
    try std.testing.expectEqual(std.os.linux.E.NOENT, failure.errno);
    try std.testing.expectEqual(@as(usize, 3), fake.next);
    for (perf_fds) |fd| try std.testing.expectEqual(@as(fd_t, -1), fd);
    try std.testing.expectEqual(
        std.os.linux.E.BADF,
        std.os.linux.errno(std.os.linux.fcntl(first_opened_fd, std.os.linux.F.GETFD, 0)),
    );
    try std.testing.expectEqual(
        std.os.linux.E.BADF,
        std.os.linux.errno(std.os.linux.fcntl(second_opened_fd, std.os.linux.F.GETFD, 0)),
    );
}

const TargetForTest = struct {
    arena: std.heap.ArenaAllocator,
    launcher: launch.Launcher,

    fn init() !TargetForTest {
        const environment: [:null]const ?[*:0]const u8 = &.{"PATH=/usr/bin:/bin"};
        return .{ .arena = .init(std.testing.allocator), .launcher = try .init(environment.ptr) };
    }

    fn deinit(self: *TargetForTest) void {
        self.launcher.deinit();
        self.arena.deinit();
    }

    fn command(self: *TargetForTest, argv: []const []const u8) !Command {
        return .{
            .raw_cmd = argv[0],
            .argv = argv,
            .program = try .prepare(self.arena.allocator(), argv, "/usr/bin:/bin"),
            .measurements = undefined,
            .sample_count = 0,
            .failed_sample_count = 0,
        };
    }

    fn start(self: *TargetForTest, argv: []const []const u8, pipe_stderr: bool) !process.Child {
        const program: launch.Program = try .prepare(self.arena.allocator(), argv, "/usr/bin:/bin");
        return startTarget(&self.launcher, &program, try self.launcher.openStreams(pipe_stderr), false);
    }
};

test "[integration] - [target start]: returns an error for a missing executable" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var target = try TargetForTest.init();
    defer target.deinit();
    const missing = try target.command(&.{"/zebrac-test-target-does-not-exist"});
    const present = try target.command(&.{"/bin/true"});
    try std.testing.expectError(error.FileNotFound, runWarmup(io, &target.launcher, &missing, null, null));
    try std.testing.expectEqual(process.Child.Term{ .exited = 0 }, try runWarmup(io, &target.launcher, &present, null, null));

    var notifier = try ChildExitNotifier.init();
    defer notifier.deinit();
    var storage: [8]u8 = undefined;
    var capture: StderrCaptureBuf = .{ .storage = &storage };
    try std.testing.expectError(error.FileNotFound, runWarmup(io, &target.launcher, &missing, &capture, &notifier));
}

test "[integration] - [preparation]: ends before every run starts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const environment: [:null]const ?[*:0]const u8 = &.{};
    var launcher = try launch.Launcher.init(environment.ptr);
    defer launcher.deinit();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    var preparation: Preparation = .{
        .command = try parseCommand(arena, try std.fmt.allocPrint(arena, "rm -f {s}", .{path}), "/usr/bin:/bin"),
        .launcher = launcher,
    };
    const only_without_the_file = try std.fmt.allocPrint(arena, "sh -c 'set -C; : >{s}'", .{path});
    var commands = [_]Command{try parseCommand(arena, only_without_the_file, "/usr/bin:/bin")};
    const config: CommandBenchmarkConfig = .{
        .min_samples = 1,
        .max_samples = 1,
        .group_budget_ns = 0,
        .allow_failures = false,
        .warmup = 3,
        .launcher = &launcher,
        .child_exit_notifier = null,
        .preparation = &preparation,
        .counters = .empty,
    };
    var buffer: [64]u8 = undefined;
    var stderr_w: Io.Writer = .fixed(&buffer);
    for (0..config.warmup) |_| {
        try runOneWarmup(std.testing.io, &commands[0], config, &commands, &stderr_w);
        try tmp.dir.access(std.testing.io, "out", .{});
    }
}

test "[failure] - [warmup wait]: kills the child when waiting fails" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const argv = [_][]const u8{ "/bin/sleep", "30" };
    var target = try TargetForTest.init();
    defer target.deinit();
    var child = try target.start(&argv, false);
    defer child.kill(io);
    const child_pid: std.posix.pid_t = @intCast(child.id.?);

    try std.testing.expectError(
        error.TargetWaitFailed,
        waitChildWith(io, &child, {}, struct {
            fn fail(_: void, _: *process.Child) error{TargetWaitFailed}!process.Child.Term {
                return error.TargetWaitFailed;
            }
        }.fail),
    );
    try std.testing.expectEqual(@as(?process.Child.Id, null), child.id);
    try std.testing.expectEqual(@as(?Io.File, null), child.stdin);
    try std.testing.expectEqual(@as(?Io.File, null), child.stdout);
    try std.testing.expectEqual(@as(?Io.File, null), child.stderr);
    try std.testing.expectError(
        error.ProcessNotFound,
        std.posix.kill(child_pid, @enumFromInt(0)),
    );
}

test "[integration] - [allowed failure wait]: drains bounded stderr without spinning" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var notifier = try ChildExitNotifier.init();
    defer notifier.deinit();
    try notifier.prepare();
    const argv = [_][]const u8{ "/bin/sh", "-c", "printf 12345678901234567890 >&2; exit 7" };
    var target = try TargetForTest.init();
    defer target.deinit();
    var child = try target.start(&argv, true);
    var storage: [8]u8 = undefined;
    var capture: StderrCaptureBuf = .{ .storage = &storage };

    const waited = try waitChildAndDrainStderr(
        io,
        &child,
        .now(io, .awake),
        &capture,
        &notifier,
    );

    try std.testing.expectEqual(process.Child.Term{ .exited = 7 }, waited.term);
    try std.testing.expectEqualStrings("12345678", capture.view().bytes);
    try std.testing.expect(capture.truncated);
    try std.testing.expectEqual(@as(?process.Child.Id, null), child.id);
    try std.testing.expectError(error.FcntlFailed, getFileStatusFlags(-1));
    try std.testing.expectError(error.FcntlFailed, setFileStatusFlags(-1, 0));
    if (openPidfd(std.os.linux.getpid())) |self_pidfd| {
        defer _ = std.os.linux.close(self_pidfd);
    } else |err| {
        try std.testing.expectEqual(error.PidfdOpenFailed, err);
    }
    try std.testing.expectError(error.PidfdOpenFailed, openPidfd(-1));
}

test "[integration] - [allowed failure wait]: no-pidfd fallback stops at the direct child" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var notifier = try ChildExitNotifier.init();
    defer notifier.deinit();
    try notifier.prepare();
    const argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30 & echo $! >&2; exit 9" };
    var target = try TargetForTest.init();
    defer target.deinit();
    var child = try target.start(&argv, true);
    var storage: [32]u8 = undefined;
    var capture: StderrCaptureBuf = .{ .storage = &storage };

    var exit_poll = [_]std.posix.pollfd{.{
        .fd = notifier.read_fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&exit_poll, 5_000));

    const wait_start: Io.Timestamp = .now(io, .awake);
    const waited = try waitChildAndDrainStderrWithPidfd(
        io,
        &child,
        wait_start,
        &capture,
        false,
        &notifier,
    );
    const wait_duration = wait_start.untilNow(io, .awake);
    const background_pid = try std.fmt.parseInt(
        std.posix.pid_t,
        std.mem.trim(u8, capture.view().bytes, " \r\n"),
        10,
    );
    defer std.posix.kill(background_pid, .KILL) catch {};

    try std.testing.expectEqual(process.Child.Term{ .exited = 9 }, waited.term);
    try std.testing.expect(waited.duration.toMilliseconds() < 25);
    try std.testing.expect(wait_duration.toMilliseconds() < 25);
}

test "[integration] - [allowed failure wait]: reports a target crash" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const argv = [_][]const u8{ "/bin/sh", "-c", "kill -SEGV $$" };
    var target = try TargetForTest.init();
    defer target.deinit();
    var child = try target.start(&argv, true);
    var storage: [16]u8 = undefined;
    var capture: StderrCaptureBuf = .{ .storage = &storage };

    const waited = try waitChildAndDrainStderr(
        io,
        &child,
        .now(io, .awake),
        &capture,
        null,
    );

    try std.testing.expectEqual(process.Child.Term{ .signal = .SEGV }, waited.term);
}

test "[unit] - [allowed failure notes]: writes saved text only after collection" {
    const saved = "first failure\n";
    const commands = [_]Command{
        .{
            .raw_cmd = "first",
            .argv = &.{},
            .measurements = undefined,
            .failed_sample_count = 3,
            .first_failure_sample = 2,
            .first_failure_exit_code = 7,
            .first_failure_stderr = .{ .bytes = saved, .truncated = false },
        },
        .{
            .raw_cmd = "second",
            .argv = &.{},
            .measurements = undefined,
            .failed_sample_count = 0,
        },
    };
    var output_storage: [1024]u8 = undefined;
    var output = Io.Writer.fixed(&output_storage);

    try writeAllowedFailureNotes(&output, &commands);

    const text = output.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "note: sample 2 for 'first' exited 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, saved) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "2 more failed samples for 'first'") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "second") == null);
}

test "[failure] - [allowed failure notes]: a stopping error prints retained notes" {
    const commands = [_]Command{
        .{
            .raw_cmd = "completed",
            .argv = &.{},
            .measurements = undefined,
            .failed_sample_count = 1,
            .first_failure_sample = 1,
            .first_failure_exit_code = 3,
            .first_failure_stderr = .{ .bytes = "completed stderr\n", .truncated = false },
        },
        .{
            .raw_cmd = "current",
            .argv = &.{},
            .measurements = undefined,
            .failed_sample_count = 1,
            .first_failure_sample = 2,
            .first_failure_exit_code = 4,
            .first_failure_stderr = .{ .bytes = "current stderr\n", .truncated = false },
        },
    };
    var output_storage: [2048]u8 = undefined;
    var output = Io.Writer.fixed(&output_storage);

    printCollectionNotesOnStop(&output, &commands);

    const text = output.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "sample 1 for 'completed' exited 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "sample 2 for 'current' exited 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "completed stderr") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "current stderr") != null);
}

test "[unit] - [command summary]: covers every measurement field" {
    const samples = [_]Sample{
        .{ .wall_time = 100, .peak_rss = 1000, .minor_faults = 10, .major_faults = 0, .cpu_cycles = 50, .instructions = 40, .cache_references = 30, .cache_misses = 20, .branch_misses = 5 },
        .{ .wall_time = 200, .peak_rss = 2000, .minor_faults = 30, .major_faults = 2, .cpu_cycles = 60, .instructions = 50, .cache_references = 35, .cache_misses = 25, .branch_misses = 6 },
    };
    var values: [2]u64 = undefined;
    const m = summarizeSamples(&samples, &values, .full);

    try std.testing.expectEqual(@as(u64, 20), m.minor_faults.median);
    try std.testing.expectEqual(@as(u64, 2), m.major_faults.max);
    try std.testing.expectEqual(Measurement.Unit.nanoseconds, m.wall_time.unit);
    try std.testing.expectEqual(Measurement.Unit.bytes, m.peak_rss.unit);
    try std.testing.expectEqual(Measurement.Unit.count, m.cpu_cycles.?.unit);
}

test "[unit] - [change cell]: shows a signed change, its range, and what is unavailable" {
    try expectChangeCell(.{ .later = changeForTest(-0.871, -0.8803, -0.861) }, "-87.1%", "-88.0% … -86.1%", true);
    try expectChangeCell(.{ .later = changeForTest(0.02, -0.001, 0.05) }, "+2.0%", "-0.1% … +5.0%", false);
    try expectChangeCell(.{ .later = changeForTest(0.0004, 0.0001, 0.0006) }, "0%", "0% … +0.1%", true);
    try expectChangeCell(.{ .later = changeForTest(-0.0004, -0.0004, 0) }, "0%", "0% … 0%", false);
    try expectChangeCell(.{ .later = .{ .center = 1.5, .range = null } }, "+150.0%", "n/a", false);
    try expectChangeCell(.{ .later = null }, "n/a", "", false);

    const some = testMeasurement(.count);
    var none = some;
    none.max = 0;
    try expectChangeCell(.of(some, null, "cpu_cycles", true), "0%", "", false);
    try expectChangeCell(.of(some, null, "cpu_cycles", false), "n/a", "", false);
    try expectChangeCell(.of(none, null, "cpu_cycles", true), "n/a", "", false);
    const changes = changesFill(changeForTest(0.1, 0.05, 0.15));
    try expectChangeCell(.of(some, changes, "cpu_cycles", true), "+10.0%", "+5.0% … +15.0%", true);
    try expectChangeCell(.of(some, changes, "cpu_cycles", false), "n/a", "", false);
}

test "[unit] - [change by round]: pairs the samples of one round and skips a metric with a zero" {
    var first: [6]Sample = undefined;
    var later: [6]Sample = undefined;
    var log_ratios: [6]f64 = undefined;
    for (&first, &later, 0..) |*a, *b, round| {
        a.* = std.mem.zeroes(Sample);
        b.* = std.mem.zeroes(Sample);
        a.wall_time = @as(u64, 1000) << @intCast(round);
        b.wall_time = a.wall_time * 2;
        a.peak_rss = 4096;
        b.peak_rss = 4096;
        a.minor_faults = 5;
        b.minor_faults = if (round == 3) 0 else 5;
    }
    const changes = changesByRound(&first, &later, &log_ratios);
    try std.testing.expectApproxEqAbs(@as(f64, 1), changes.wall_time.?.center, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1), changes.wall_time.?.range.?.low, 1e-12);
    try std.testing.expectEqual(@as(f64, 0), changes.peak_rss.?.center);
    try std.testing.expect(!changes.peak_rss.?.isClear());
    try std.testing.expectEqual(@as(?Change, null), changes.minor_faults);
    try std.testing.expectEqual(@as(?Change, null), changes.major_faults);
}

fn expectRoundPermutation(order: CommandRoundOrder) !void {
    for (0..order.command_count) |position| {
        try std.testing.expectEqual(position, order.positionOf(order.commandAt(position)));
    }
    var seen: [64]bool = @splat(false);
    std.debug.assert(order.command_count <= seen.len);
    for (0..order.command_count) |position| {
        const command_index = order.commandAt(position);
        try std.testing.expect(command_index < order.command_count);
        try std.testing.expect(!seen[command_index]);
        seen[command_index] = true;
    }
}

fn expectCommandOrderPrefixLimits(
    command_count: usize,
    round_count: usize,
    include_warmup_boundary: bool,
    previous_pair_limit: u64,
) !u64 {
    const max_test_commands = 64;
    std.debug.assert(command_count <= max_test_commands);
    var position_counts: [max_test_commands][max_test_commands]u64 = @splat(@splat(0));
    var pair_counts: [max_test_commands][max_test_commands]u64 = @splat(@splat(0));
    var previous: ?usize = if (include_warmup_boundary)
        CommandRoundOrder.beforeFirstMeasured(command_count, 1).commandAt(command_count - 1)
    else
        null;

    for (0..round_count) |round_index| {
        const order = CommandRoundOrder.measured(command_count, @intCast(round_index));
        try expectRoundPermutation(order);
        for (0..command_count) |position| {
            const command_index = order.commandAt(position);
            position_counts[command_index][position] += 1;
            if (previous) |before| pair_counts[before][command_index] += 1;
            previous = command_index;
        }

        for (0..command_count) |command_index| {
            var least = position_counts[command_index][0];
            var most = least;
            for (position_counts[command_index][0..command_count]) |count| {
                least = @min(least, count);
                most = @max(most, count);
            }
            try std.testing.expect(most - least <= 1);
        }

        var least_pair = pair_counts[0][0];
        var most_pair = least_pair;
        for (pair_counts[0..command_count]) |row| {
            for (row[0..command_count]) |count| {
                least_pair = @min(least_pair, count);
                most_pair = @max(most_pair, count);
            }
        }
        try std.testing.expect(most_pair - least_pair <= previous_pair_limit);
    }

    var least_pair = pair_counts[0][0];
    var most_pair = least_pair;
    for (pair_counts[0..command_count]) |row| {
        for (row[0..command_count]) |count| {
            least_pair = @min(least_pair, count);
            most_pair = @max(most_pair, count);
        }
    }
    return most_pair - least_pair;
}

test "[property] - [command order]: balances positions and previous commands" {
    const expected_three = [6][3]usize{
        .{ 0, 1, 2 },
        .{ 2, 0, 1 },
        .{ 1, 2, 0 },
        .{ 0, 2, 1 },
        .{ 1, 0, 2 },
        .{ 2, 1, 0 },
    };
    for (expected_three, 0..) |expected, round_index| {
        const order = CommandRoundOrder.measured(3, round_index);
        for (expected, 0..) |command_index, position| {
            try std.testing.expectEqual(command_index, order.commandAt(position));
        }
    }

    for (1..13) |command_count| {
        const expected_pair_limit: u64 = switch (command_count) {
            1 => 0,
            2, 3, 4 => @intCast(command_count - 1),
            else => if (command_count % 2 == 1)
                @intCast(command_count - 1)
            else
                @intCast(2 * (command_count - 1)),
        };
        const period_rounds: usize = @intCast(
            commandOrderCycleCount(command_count) * @as(u128, command_count),
        );
        try std.testing.expectEqual(
            @as(u64, 0),
            try expectCommandOrderPrefixLimits(
                command_count,
                period_rounds,
                true,
                expected_pair_limit,
            ),
        );
        _ = try expectCommandOrderPrefixLimits(
            command_count,
            period_rounds + command_count + 1,
            false,
            expected_pair_limit,
        );
    }

    for ([_]usize{ 13, 16, 31, 32, 63, 64 }) |command_count| {
        const expected_pair_limit: u64 = if (command_count % 2 == 1)
            @intCast(command_count - 1)
        else
            @intCast(2 * (command_count - 1));
        _ = try expectCommandOrderPrefixLimits(
            command_count,
            2 * command_count + 1,
            true,
            expected_pair_limit,
        );
    }
}

test "[property] - [command order]: circles balance every distinct command pair" {
    for (5..33) |command_count| {
        var pair_counts: [32][32]u32 = @splat(@splat(0));
        const cycle_count: usize = @intCast(commandOrderCycleCount(command_count));
        for (0..cycle_count) |cycle_index| {
            const order = CommandRoundOrder.init(command_count, cycle_index, 0);
            var seen: [32]bool = @splat(false);
            for (0..command_count) |position| {
                const before = order.commandAt(position);
                const after = order.commandAt((position + 1) % command_count);
                try std.testing.expect(!seen[before]);
                seen[before] = true;
                pair_counts[before][after] += 1;
            }
        }

        const expected: u32 = @intCast(cycle_count / (command_count - 1));
        for (pair_counts[0..command_count], 0..) |row, before| {
            for (row[0..command_count], 0..) |count, after| {
                try std.testing.expectEqual(
                    if (before == after) @as(u32, 0) else expected,
                    count,
                );
            }
        }
    }
}

test "[property] - [command order]: warmups lead into measured round zero" {
    for (1..13) |command_count| {
        for (1..2 * command_count + 2) |warmup_count| {
            var previous_order: ?CommandRoundOrder = null;
            for (0..warmup_count) |warmup_round| {
                const order = CommandRoundOrder.beforeFirstMeasured(
                    command_count,
                    warmup_count - warmup_round,
                );
                try expectRoundPermutation(order);
                if (previous_order) |before| {
                    try std.testing.expectEqual(
                        before.commandAt(command_count - 1),
                        order.commandAt(0),
                    );
                }
                previous_order = order;
            }
            try std.testing.expectEqual(
                previous_order.?.commandAt(command_count - 1),
                CommandRoundOrder.measured(command_count, 0).commandAt(0),
            );
        }
    }
}

test "[unit] - [round stop]: checks time only at equal-count boundaries" {
    try std.testing.expect(shouldRunAnotherRound(0, 1, 10, 500, 0));
    try std.testing.expect(!shouldRunAnotherRound(1, 1, 10, 500, 0));
    try std.testing.expect(shouldRunAnotherRound(1, 2, 10, 500, 100));
    try std.testing.expect(shouldRunAnotherRound(2, 2, 10, 99, 100));
    try std.testing.expect(!shouldRunAnotherRound(2, 2, 10, 100, 100));
    try std.testing.expect(!shouldRunAnotherRound(3, 1, 3, 0, 100));
}

test "[regression] - [duration parser]: rejects group budget overflow" {
    const max_duration_ms = std.math.maxInt(u64) / std.time.ns_per_ms;
    try std.testing.expectEqual(
        max_duration_ms * std.time.ns_per_ms,
        try durationNsFromMs(max_duration_ms),
    );
    try std.testing.expectError(error.DurationTooLarge, durationNsFromMs(max_duration_ms + 1));

    const two_command_max = maximumDurationMs(2);
    _ = try groupDurationNsFromMs(two_command_max, 2);
    try std.testing.expectError(
        error.DurationTooLarge,
        groupDurationNsFromMs(two_command_max + 1, 2),
    );
    try std.testing.expectError(
        error.DurationTooLarge,
        groupDurationNsFromMs(max_duration_ms, 2),
    );
}

test "[regression] - [run input]: command and sample errors win before duration overflow" {
    const overflow_ms = std.math.maxInt(u64) / std.time.ns_per_ms + 1;
    const cases = [_]struct {
        command_count: usize,
        min_samples: u64,
        max_samples: u64,
        expected: RunInputError,
    }{
        .{ .command_count = 0, .min_samples = 0, .max_samples = 0, .expected = error.MissingCommand },
        .{ .command_count = 1, .min_samples = 0, .max_samples = 1, .expected = error.MinSamplesZero },
        .{ .command_count = 1, .min_samples = 1, .max_samples = 0, .expected = error.MaxSamplesZero },
        .{ .command_count = 1, .min_samples = 2, .max_samples = 1, .expected = error.MinSamplesExceedsMax },
        .{ .command_count = 1, .min_samples = 1, .max_samples = 1, .expected = error.DurationTooLarge },
    };
    for (cases) |case| {
        try std.testing.expectError(
            case.expected,
            validateRunInput(
                case.command_count,
                case.min_samples,
                case.max_samples,
                overflow_ms,
            ),
        );
    }
}

test "[edge] - [change text]: stays short and exact at every step of the scale" {
    const cases = [_]struct { percent: f64, want: []const u8 }{
        .{ .percent = 0, .want = "0%" },
        .{ .percent = 0.049, .want = "0%" },
        .{ .percent = -0.049, .want = "0%" },
        .{ .percent = 0.051, .want = "+0.1%" },
        .{ .percent = -0.051, .want = "-0.1%" },
        .{ .percent = -99.96, .want = "-100.0%" },
        .{ .percent = 771.4, .want = "+771.4%" },
        .{ .percent = 999.94, .want = "+999.9%" },
        .{ .percent = 999.96, .want = "+1000%" },
        .{ .percent = 1634.7, .want = "+1635%" },
        .{ .percent = 9999.4, .want = "+9999%" },
        .{ .percent = 10_000, .want = "+10.0K%" },
        .{ .percent = 546_182.2, .want = "+546K%" },
        .{ .percent = 5_461_822, .want = "+5.46M%" },
        .{ .percent = 7.25e9, .want = "+7.25G%" },
        .{ .percent = 9.99e14, .want = "+999T%" },
        .{ .percent = 1e15, .want = ">999T%" },
        .{ .percent = std.math.inf(f64), .want = ">999T%" },
    };
    for (cases) |c| try expectPercent(c.want, c.percent / 100);

    var fraction: f64 = 1e-4;
    while (fraction < 1e19) : (fraction *= 1.0007) {
        var buf: [64]u8 = undefined;
        try std.testing.expect(percentText(&buf, fraction).len <= 8);
    }
}

test "[edge] - [run input]: the default minimum gives way to a lower maximum" {
    const cases = [_]struct { max_samples: u64, want: u64 }{
        .{ .max_samples = 0, .want = 1 },
        .{ .max_samples = 1, .want = 1 },
        .{ .max_samples = 5, .want = 5 },
        .{ .max_samples = 6, .want = 6 },
        .{ .max_samples = 7, .want = 6 },
        .{ .max_samples = help.max_samples_cap, .want = 6 },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, defaultMinSamples(c.max_samples));
}

test "[unit] - [optional table row]: uses one major-fault choice for every command" {
    const zero_faults = Measurement{
        .q1 = 0,
        .median = 0,
        .q3 = 0,
        .min = 0,
        .max = 0,
        .mean = 0,
        .std_dev = 0,
        .outlier_count = 0,
        .sample_count = 8,
        .unit = .count,
    };
    const zero_measurements = tableFixtureMeasurements(zero_faults);
    const fault_measurements = tableFixtureMeasurements(TableFixtures.faults);
    var commands = [_]Command{
        .{
            .raw_cmd = "first",
            .argv = &.{},
            .measurements = zero_measurements,
            .failed_sample_count = 0,
        },
        .{
            .raw_cmd = "second",
            .argv = &.{},
            .measurements = zero_measurements,
            .failed_sample_count = 0,
        },
        .{
            .raw_cmd = "third",
            .argv = &.{},
            .measurements = zero_measurements,
            .failed_sample_count = 0,
        },
    };

    try std.testing.expect(!anyCommandHasMajorFaults(&commands));
    var out_buf: [8192]u8 = undefined;
    const out = try renderResultsTableForTest(
        &out_buf,
        zero_measurements,
        null,
        .no_color,
        false,
    );
    try std.testing.expect(std.mem.indexOf(u8, out, "major_faults") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "minor_faults") != null);

    commands[2].measurements = fault_measurements;
    const show_major_faults = anyCommandHasMajorFaults(&commands);
    try std.testing.expect(show_major_faults);
    for (commands, 0..) |command, command_index| {
        var table_buf: [8192]u8 = undefined;
        const changes: ?Command.Changes = if (command_index == 0) null else .{};
        const table = try renderResultsTableForTest(
            &table_buf,
            command.measurements,
            changes,
            .no_color,
            show_major_faults,
        );
        try std.testing.expect(std.mem.indexOf(u8, table, "major_faults") != null);
    }

    commands[0].measurements = fault_measurements;
    commands[2].measurements = zero_measurements;
    try std.testing.expect(anyCommandHasMajorFaults(&commands));
    for (commands, 0..) |command, command_index| {
        var table_buf: [8192]u8 = undefined;
        const changes: ?Command.Changes = if (command_index == 0) null else .{};
        const table = try renderResultsTableForTest(
            &table_buf,
            command.measurements,
            changes,
            .no_color,
            true,
        );
        try std.testing.expect(std.mem.indexOf(u8, table, "major_faults") != null);
    }
}

test "[unit] - [comparison table]: renders signed and unavailable changes in every row" {
    const measurements = measurementsFill(testMeasurement(.count));
    const changes = changesFill(changeForTest(0.1, 0.05, 0.15));
    var out_buf: [8192]u8 = undefined;
    const out = try renderResultsTableForTest(&out_buf, measurements, changes, .no_color, true);
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, out, "+10.0%  +5.0% … +15.0%\n"));
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, out, sep_mean));
    try std.testing.expect(std.mem.find(u8, out, "change    95% range\n") != null);

    var one_sample = testMeasurement(.count);
    one_sample.sample_count = 1;
    for ([_]?Command.Changes{ null, changes }) |list| {
        var buf: [8192]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        const term = Io.Terminal{ .writer = &w, .mode = .no_color };
        const summary = measurementsFill(one_sample);
        try printResultsTable(&w, term, TableLayout.compute(summary, list, true, true, false), summary, list, true, true, false);
        try std.testing.expectEqual(@as(usize, 18), std.mem.count(u8, w.buffered(), "n/a"));
    }

    for (&[_]Io.Terminal.Mode{ .no_color, .escape_codes }) |mode| {
        try tableAlignmentInvariantsTest(mode, .mixed_units);
        try tableAlignmentInvariantsTest(mode, .zero_delta);
    }
}

test "[unit] - [number formatting]: scales units and preserves table alignment" {
    const scale_cases = [_]struct { x: f64, unit: Measurement.Unit, suffix: []const u8, val: f64 }{
        .{ .x = 5.0 * 1_000_000_000.0, .unit = .nanoseconds, .suffix = "s", .val = 5.0 },
        .{ .x = 1.5 * 1_000_000.0, .unit = .nanoseconds, .suffix = "ms", .val = 1.5 },
        .{ .x = 1.5 * 1_000.0, .unit = .nanoseconds, .suffix = "µs", .val = 1.5 },
        .{ .x = 60.0 * 1_000_000_000.0, .unit = .nanoseconds, .suffix = "m", .val = 1.0 },
        .{ .x = 3600.0 * 1_000_000_000.0, .unit = .nanoseconds, .suffix = "h", .val = 1.0 },
        .{ .x = 2048, .unit = .bytes, .suffix = "KB", .val = 2.048 },
        .{ .x = 42, .unit = .count, .suffix = plain_unit_suffix, .val = 42 },
    };
    for (scale_cases) |c| {
        const s = scaleUnit(c.x, c.unit);
        try std.testing.expectEqualStrings(c.suffix, s.suffix);
        try std.testing.expectApproxEqAbs(c.val, s.val, 0.001);
    }

    const display_cases = [_]struct { x: f64, unit: Measurement.Unit, want: []const u8 }{
        .{ .x = 999_499.0, .unit = .bytes, .want = "999KB" },
        .{ .x = 999_999.0, .unit = .bytes, .want = "1.00MB" },
        .{ .x = 999_499_999.0, .unit = .bytes, .want = "999MB" },
        .{ .x = 999_500_000.0, .unit = .bytes, .want = "1.00GB" },
        .{ .x = 999_499_999_999.0, .unit = .bytes, .want = "999GB" },
        .{ .x = 999_500_000_000.0, .unit = .bytes, .want = "1.00TB" },
        .{ .x = 999_499_999.0, .unit = .nanoseconds, .want = "999ms" },
        .{ .x = 999_999_999.0, .unit = .nanoseconds, .want = "1.00s" },
        .{ .x = 59_999_999_999.0, .unit = .nanoseconds, .want = "1.00m" },
    };
    for (display_cases) |c| try expectScaledDisplay(c.x, c.unit, c.want);

    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), measureUnit(&buf, 1.5 * 1_000.0, .nanoseconds));
    try std.testing.expectEqual(measureScaledValueVis(&buf, 62.3), measureUnit(&buf, 62.3, .count));

    var w = std.Io.Writer.fixed(&buf);
    try printNum3SigFigs(&w, 5.0);
    try std.testing.expectEqualStrings("5.00", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try printNum3SigFigs(&w, 1234);
    try std.testing.expectEqualStrings("1234", w.buffered());

    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |n| {
        w = std.Io.Writer.fixed(&buf);
        try printNum3SigFigs(&w, n);
        try std.testing.expectEqualStrings("n/a", w.buffered());
    }
    try std.testing.expectEqual(@as(usize, 3), measureScaledValueVis(&buf, std.math.nan(f64)));
    try std.testing.expectEqual(@as(usize, 3), measureUnit(&buf, std.math.inf(f64), .bytes));
    try std.testing.expectEqual(@as(usize, 3), measureUnit(&buf, std.math.nan(f64), .nanoseconds));
}

fn reportMeasurementForTest(
    unit: Measurement.Unit,
    mean: f64,
    std_dev: f64,
    min: u64,
    max: u64,
    outliers: u64,
    count: u64,
) Measurement {
    return .{
        .unit = unit,
        .mean = mean,
        .std_dev = std_dev,
        .min = min,
        .max = max,
        .q1 = min,
        .median = min + (max - min) / 2,
        .q3 = max,
        .outlier_count = outliers,
        .sample_count = count,
    };
}

fn reportCommandForTest(which: enum { a, b, c, zero, extreme }, count: u64) Command {
    const m = reportMeasurementForTest;
    const measurements: Command.Measurements = switch (which) {
        .a => .{
            .wall_time = m(.nanoseconds, 659_000, 27_800, 638_000, 719_000, 1, count),
            .cpu_time = m(.nanoseconds, 123_456_789_012_345, 98_765_432_109, 1, 234_567_890_123_456, count, count),
            .peak_rss = m(.bytes, 1_160_000, 23_200, 1_150_000, 1_220_000, 0, count),
            .minor_faults = m(.count, 62.3, 0.58, 60, 63, 0, count),
            .major_faults = m(.count, 0, 0, 0, 0, 0, count),
            .cpu_cycles = m(.count, 584_000, 233_000, 334_000, 795_000, 2, count),
            .instructions = m(.count, 999_499, 0, 999_499, 999_499, 0, count),
            .cache_references = m(.count, 10_000, 10, 9_990, 10_010, 0, count),
            .cache_misses = m(.count, 0, 0, 0, 0, 0, count),
            .branch_misses = m(.count, 9, 2, 5, 12, 0, count),
        },
        .b => .{
            .wall_time = m(.nanoseconds, 1_500_000, 100_000, 1_000_000, 2_000_000, 12, count),
            .cpu_time = m(.nanoseconds, 123_456_789_012_345, 98_765_432_109, 1, 234_567_890_123_456, count, count),
            .peak_rss = m(.bytes, 999_500, 500, 999_000, 1_000_000, 0, count),
            .minor_faults = m(.count, 62.300001, 0.58, 60, 63, 0, count),
            .major_faults = m(.count, 1, 0.5, 0, 3, 0, count),
            .cpu_cycles = m(.count, 584_000_000, 233_000_000, 334_000_000, 795_000_000, 0, count),
            .instructions = m(.count, 999_500, 0, 999_500, 999_500, 0, count),
            .cache_references = m(.count, 250, 25, 200, 300, 0, count),
            .cache_misses = m(.count, 1.25, 1, 0, 4, 0, count),
            .branch_misses = m(.count, 9_000, 2_000, 5_000, 12_000, 0, count),
        },
        .c => .{
            .wall_time = m(.nanoseconds, 3_600_000_000, 600_000_000, 1_000_000, 59_999_999_999, 0, count),
            .cpu_time = m(.nanoseconds, 123_456_789_012_345, 98_765_432_109, 1, 234_567_890_123_456, count, count),
            .peak_rss = m(.bytes, 1_100_000_000, 1_000_000, 1_050_000_000, 1_150_000_000, 1200, count),
            .minor_faults = m(.count, 620, 5, 600, 640, 0, count),
            .major_faults = m(.count, 0, 0, 0, 0, 0, count),
            .cpu_cycles = m(.count, 42, 0, 42, 42, 0, count),
            .instructions = m(.count, 1_000_000_000_000, 1_000_000_000, 900_000_000_000, 1_100_000_000_000, 0, count),
            .cache_references = m(.count, 9, 3, 1, 15, 0, count),
            .cache_misses = m(.count, 0, 0, 0, 0, 0, count),
            .branch_misses = m(.count, 9.0000001, 2, 5, 12, 0, count),
        },
        .zero, .extreme => blk: {
            const value: u64 = if (which == .zero) 0 else std.math.maxInt(u64);
            var result: Command.Measurements = undefined;
            inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
                @field(result, field) = m(
                    measurementFieldMeta(field).unit,
                    @floatFromInt(value),
                    0,
                    value,
                    value,
                    0,
                    count,
                );
            }
            break :blk result;
        },
    };
    return .{
        .raw_cmd = switch (which) {
            .a => "demo --mode alpha",
            .b => "demo --mode beta",
            .c => "demo --mode gamma",
            .zero => "demo --mode zero",
            .extreme => "demo --mode extreme",
        },
        .argv = &.{},
        .measurements = measurements,
        .sample_count = @intCast(count),
        .failed_sample_count = 0,
    };
}

fn reportCommandsForTest(name: []const u8, storage: *[3]Command) ![]Command {
    const commands = try reportSummariesForTest(name, storage);
    for (commands[1..]) |*command| {
        command.changes = .{};
        inline for (comptime std.meta.fieldNames(Command.Changes)) |field| {
            const before = @as(?Measurement, @field(commands[0].measurements, field)).?.mean;
            const after = @as(?Measurement, @field(command.measurements, field)).?.mean;
            if (before > 0 and after > 0) {
                const center = after / before - 1;
                @field(command.changes.?, field) = .{
                    .center = center,
                    .range = if (command.sample_count < 6) null else .{ .low = center - 0.01, .high = center + 0.01 },
                };
            }
        }
    }
    return commands;
}

fn reportSummariesForTest(name: []const u8, storage: *[3]Command) ![]Command {
    storage[0] = reportCommandForTest(.a, 100);
    if (std.mem.eql(u8, name, "single")) return storage[0..1];
    if (std.mem.eql(u8, name, "single-wide")) {
        storage[0] = reportCommandForTest(.c, 10_000);
        return storage[0..1];
    }
    storage[1] = reportCommandForTest(.a, 100);
    if (std.mem.eql(u8, name, "aa")) return storage[0..2];
    storage[1] = reportCommandForTest(.b, 100);
    storage[1].failed_sample_count = 3;
    if (std.mem.eql(u8, name, "ab")) return storage[0..2];
    if (std.mem.eql(u8, name, "three")) {
        storage.* = .{ reportCommandForTest(.a, 10_000), reportCommandForTest(.b, 10_000), reportCommandForTest(.c, 10_000) };
        storage[2].failed_sample_count = 10_000;
        return storage;
    }
    if (std.mem.eql(u8, name, "zero")) {
        storage.* = .{ reportCommandForTest(.zero, 2), reportCommandForTest(.zero, 2), undefined };
        return storage[0..2];
    }
    if (std.mem.eql(u8, name, "extreme")) {
        storage.* = .{ reportCommandForTest(.zero, 5), reportCommandForTest(.extreme, 5), undefined };
        return storage[0..2];
    }
    if (std.mem.eql(u8, name, "headings")) {
        storage[0].raw_cmd = "demo --label 'café' --text 'a command heading longer than the numeric grid remains outside the table'";
        storage[1].raw_cmd = "demo --tab '\t' --lines 'first\nsecond'";
        return storage[0..2];
    }
    const count = std.fmt.parseInt(u64, name, 10) catch return error.UnknownReportCase;
    if (count != 1 and count != 2 and count != 3 and count != 5) return error.UnknownReportCase;
    storage.* = .{ reportCommandForTest(.a, count), reportCommandForTest(.b, count), undefined };
    for (storage[0..2]) |*command| {
        inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
            var measurement = @as(?Measurement, @field(command.measurements, field)).?;
            measurement.outlier_count = 0;
            if (count == 1) {
                measurement.mean = @floatFromInt(measurement.min);
                measurement.std_dev = 0;
                measurement.max = measurement.min;
                measurement.q1 = measurement.min;
                measurement.median = measurement.min;
                measurement.q3 = measurement.min;
            }
            @field(command.measurements, field) = measurement;
        }
    }
    if (count == 1) storage[1].failed_sample_count = 1;
    return storage[0..2];
}

const ExpectedReportsForTest = struct {
    const single =
        \\Benchmark 1 (100 runs): demo --mode alpha
        \\  measurement         mean ± σ          min … max     outliers
        \\  wall_time          659µs ± 27.8µs   638µs … 719µs     1 (1%)
        \\  peak_rss          1.16MB ± 23.2KB  1.15MB … 1.22MB    0 (0%)
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0      0 (0%)
        \\  cpu_cycles          584K ± 233K      334K … 795K      2 (2%)
        \\  instructions        999K ± 0.00      999K … 999K      0 (0%)
        \\  cache_references   10.0K ± 10.0     9.99K … 10.0K     0 (0%)
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00      0 (0%)
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0      0 (0%)
        \\
    ;
    const aa =
        \\Benchmark 1 (100 runs): demo --mode alpha
        \\  measurement         mean ± σ          min … max     outliers  change    95% range
        \\  wall_time          659µs ± 27.8µs   638µs … 719µs     1 (1%)      0%
        \\  peak_rss          1.16MB ± 23.2KB  1.15MB … 1.22MB    0 (0%)      0%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0      0 (0%)      0%
        \\  cpu_cycles          584K ± 233K      334K … 795K      2 (2%)      0%
        \\  instructions        999K ± 0.00      999K … 999K      0 (0%)      0%
        \\  cache_references   10.0K ± 10.0     9.99K … 10.0K     0 (0%)      0%
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00      0 (0%)     n/a
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0      0 (0%)      0%
        \\Benchmark 2 (100 runs): demo --mode alpha
        \\  measurement         mean ± σ          min … max     outliers  change    95% range
        \\  wall_time          659µs ± 27.8µs   638µs … 719µs     1 (1%)      0%  -1.0% … +1.0%
        \\  peak_rss          1.16MB ± 23.2KB  1.15MB … 1.22MB    0 (0%)      0%  -1.0% … +1.0%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0      0 (0%)      0%  -1.0% … +1.0%
        \\  cpu_cycles          584K ± 233K      334K … 795K      2 (2%)      0%  -1.0% … +1.0%
        \\  instructions        999K ± 0.00      999K … 999K      0 (0%)      0%  -1.0% … +1.0%
        \\  cache_references   10.0K ± 10.0     9.99K … 10.0K     0 (0%)      0%  -1.0% … +1.0%
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00      0 (0%)     n/a
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0      0 (0%)      0%  -1.0% … +1.0%
        \\
    ;
    const ab =
        \\Benchmark 1 (100 runs): demo --mode alpha
        \\  measurement         mean ± σ          min … max     outliers   change      95% range
        \\  wall_time          659µs ± 27.8µs   638µs … 719µs    1  (1%)       0%
        \\  peak_rss          1.16MB ± 23.2KB  1.15MB … 1.22MB   0  (0%)       0%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0     0  (0%)       0%
        \\  major_faults        0.00 ± 0.00      0.00 … 0.00     0  (0%)      n/a
        \\  cpu_cycles          584K ± 233K      334K … 795K     2  (2%)       0%
        \\  instructions        999K ± 0.00      999K … 999K     0  (0%)       0%
        \\  cache_references   10.0K ± 10.0     9.99K … 10.0K    0  (0%)       0%
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00     0  (0%)      n/a
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0     0  (0%)       0%
        \\Benchmark 2 (100 runs, 3 failed): demo --mode beta
        \\  measurement         mean ± σ          min … max     outliers   change      95% range
        \\  wall_time         1.50ms ± 100µs   1.00ms … 2.00ms  12 (12%)  +127.6%  +126.6% … +128.6%
        \\  peak_rss          1.00MB ± 500      999KB … 1.00MB   0  (0%)   -13.8%   -14.8% … -12.8%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0     0  (0%)       0%    -1.0% … +1.0%
        \\  major_faults        1.00 ± 0.50      0.00 … 3.00     0  (0%)      n/a
        \\  cpu_cycles          584M ± 233M      334M … 795M     0  (0%)  +99.9K%  +99.9K% … +99.9K%
        \\  instructions       1.00M ± 0.00     1.00M … 1.00M    0  (0%)       0%    -1.0% … +1.0%
        \\  cache_references     250 ± 25.0       200 … 300      0  (0%)   -97.5%   -98.5% … -96.5%
        \\  cache_misses        1.25 ± 1.00      0.00 … 4.00     0  (0%)      n/a
        \\  branch_misses      9.00K ± 2.00K    5.00K … 12.0K    0  (0%)  +99.9K%  +99.9K% … +99.9K%
        \\
    ;
    const three =
        \\Benchmark 1 (10000 runs): demo --mode alpha
        \\  measurement         mean ± σ          min … max       outliers   change      95% range
        \\  wall_time          659µs ± 27.8µs   638µs … 719µs      1  (0%)       0%
        \\  peak_rss          1.16MB ± 23.2KB  1.15MB … 1.22MB     0  (0%)       0%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0       0  (0%)       0%
        \\  major_faults        0.00 ± 0.00      0.00 … 0.00       0  (0%)      n/a
        \\  cpu_cycles          584K ± 233K      334K … 795K       2  (0%)       0%
        \\  instructions        999K ± 0.00      999K … 999K       0  (0%)       0%
        \\  cache_references   10.0K ± 10.0     9.99K … 10.0K      0  (0%)       0%
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00       0  (0%)      n/a
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0       0  (0%)       0%
        \\Benchmark 2 (10000 runs): demo --mode beta
        \\  measurement         mean ± σ          min … max       outliers   change      95% range
        \\  wall_time         1.50ms ± 100µs   1.00ms … 2.00ms    12  (0%)  +127.6%  +126.6% … +128.6%
        \\  peak_rss          1.00MB ± 500      999KB … 1.00MB     0  (0%)   -13.8%   -14.8% … -12.8%
        \\  minor_faults        62.3 ± 0.58      60.0 … 63.0       0  (0%)       0%    -1.0% … +1.0%
        \\  major_faults        1.00 ± 0.50      0.00 … 3.00       0  (0%)      n/a
        \\  cpu_cycles          584M ± 233M      334M … 795M       0  (0%)  +99.9K%  +99.9K% … +99.9K%
        \\  instructions       1.00M ± 0.00     1.00M … 1.00M      0  (0%)       0%    -1.0% … +1.0%
        \\  cache_references     250 ± 25.0       200 … 300        0  (0%)   -97.5%   -98.5% … -96.5%
        \\  cache_misses        1.25 ± 1.00      0.00 … 4.00       0  (0%)      n/a
        \\  branch_misses      9.00K ± 2.00K    5.00K … 12.0K      0  (0%)  +99.9K%  +99.9K% … +99.9K%
        \\Benchmark 3 (10000 runs, 10000 failed): demo --mode gamma
        \\  measurement         mean ± σ          min … max       outliers   change      95% range
        \\  wall_time          3.60s ± 600ms   1.00ms … 1.00m      0  (0%)   +546K%   +546K% … +546K%
        \\  peak_rss          1.10GB ± 1.00MB  1.05GB … 1.15GB  1200 (12%)  +94.7K%  +94.7K% … +94.7K%
        \\  minor_faults         620 ± 5.00       600 … 640        0  (0%)  +895.2%  +894.2% … +896.2%
        \\  major_faults        0.00 ± 0.00      0.00 … 0.00       0  (0%)      n/a
        \\  cpu_cycles          42.0 ± 0.00      42.0 … 42.0       0  (0%)  -100.0%  -101.0% … -99.0%
        \\  instructions       1.00T ± 1.00G     900G … 1.10T      0  (0%)   +100M%   +100M% … +100M%
        \\  cache_references    9.00 ± 3.00      1.00 … 15.0       0  (0%)   -99.9%  -100.9% … -98.9%
        \\  cache_misses        0.00 ± 0.00      0.00 … 0.00       0  (0%)      n/a
        \\  branch_misses       9.00 ± 2.00      5.00 … 12.0       0  (0%)       0%    -1.0% … +1.0%
        \\
    ;
};

test "[regression] - [report output]: prints four complete reports" {
    const cases = .{
        .{ "single", ExpectedReportsForTest.single },
        .{ "aa", ExpectedReportsForTest.aa },
        .{ "ab", ExpectedReportsForTest.ab },
        .{ "three", ExpectedReportsForTest.three },
    };
    inline for (cases) |case| {
        var storage: [3]Command = undefined;
        const commands = try reportCommandsForTest(case[0], &storage);
        var buffer: [16 * 1024]u8 = undefined;
        var writer = Io.Writer.fixed(&buffer);
        const terminal = Io.Terminal{ .writer = &writer, .mode = .no_color };
        try printCommandResults(&writer, terminal, commands);
        try std.testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "[unit] - [missing counters]: the table leaves their rows out, and the JSON has null" {
    var storage: [3]Command = undefined;
    const commands = try reportCommandsForTest("ab", &storage);
    var samples: [2]Sample = @splat(sampleWith("instructions", 5));
    for (commands) |*command| {
        command.sample_count = 2;
        command.samples = &samples;
        command.failed_sample_count = 0;
        inline for (perf_measurements) |counter| {
            if (comptime !std.mem.eql(u8, counter.name, "instructions")) @field(command.measurements, counter.name) = null;
        }
    }
    var buffer: [16 * 1024]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    try printCommandResults(&writer, .{ .writer = &writer, .mode = .no_color }, commands[0..1]);
    try std.testing.expectEqualStrings(
        \\Benchmark 1 (2 runs): demo --mode alpha
        \\  measurement     mean ± σ          min … max     outliers
        \\  wall_time      659µs ± 27.8µs   638µs … 719µs     1 (1%)
        \\  peak_rss      1.16MB ± 23.2KB  1.15MB … 1.22MB    0 (0%)
        \\  minor_faults    62.3 ± 0.58      60.0 … 63.0      0 (0%)
        \\  instructions    999K ± 0.00      999K … 999K      0 (0%)
        \\
    , writer.buffered());

    writer = .fixed(&buffer);
    try printJsonOutput(&writer, commands, .{
        .duration_ms = 0,
        .min_samples = 2,
        .max_samples = 2,
        .max_samples_requested = null,
        .warmup = 0,
        .allow_failures = false,
        .samples_stopped_by = .max_samples,
    });
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    for (parsed.value.object.get("results").?.array.items) |result| {
        const exported = result.object.get("samples").?.object;
        inline for (perf_measurements) |counter| {
            const counted = comptime std.mem.eql(u8, counter.name, "instructions");
            try std.testing.expectEqual(counted, result.object.get(counter.name).? != .null);
            try std.testing.expectEqual(counted, exported.get(counter.name).? != .null);
        }
        try std.testing.expectEqual(@as(usize, 2), exported.get("wall_time").?.array.items.len);
        try std.testing.expect(result.object.get("ratios").?.object.get("instructions_per_cycle").? == .null);
        try std.testing.expect(result.object.get("ratios").?.object.get("cache_misses_per_reference").? == .null);
    }
}

const ReportColumnsForTest = struct {
    name: []const u8,
    command_count: usize,
    rows_per_command: usize,
    mean_separator: usize = 26,
    minmax_separator: usize = 43,
    with_change: bool = true,
};

const report_cases_for_test = [_]ReportColumnsForTest{
    .{ .name = "single", .command_count = 1, .rows_per_command = 8, .with_change = false },
    .{ .name = "aa", .command_count = 2, .rows_per_command = 8 },
    .{ .name = "ab", .command_count = 2, .rows_per_command = 9 },
    .{ .name = "three", .command_count = 3, .rows_per_command = 9 },
    .{ .name = "single-wide", .command_count = 1, .rows_per_command = 8, .with_change = false },
    .{ .name = "1", .command_count = 2, .rows_per_command = 8, .minmax_separator = 40 },
    .{ .name = "2", .command_count = 2, .rows_per_command = 9 },
    .{ .name = "3", .command_count = 2, .rows_per_command = 9 },
    .{ .name = "5", .command_count = 2, .rows_per_command = 9 },
    .{ .name = "zero", .command_count = 2, .rows_per_command = 8 },
    .{ .name = "extreme", .command_count = 2, .rows_per_command = 9, .mean_separator = 30, .minmax_separator = 51 },
    .{ .name = "headings", .command_count = 2, .rows_per_command = 9 },
};

fn requireReportForTest(ok: bool) error{BadReport}!void {
    if (!ok) return error.BadReport;
}

fn reportColumnForTest(line: []const u8, byte_index: usize) !usize {
    return std.unicode.utf8CountCodepoints(line[0..byte_index]) catch error.BadReport;
}

fn checkReportColumnsForTest(report: []const u8, expected: ReportColumnsForTest) !void {
    const names = [_][]const u8{ "wall_time", "peak_rss", "minor_faults", "major_faults", "cpu_cycles", "instructions", "cache_references", "cache_misses", "branch_misses" };
    var headings: usize = 0;
    var headers: usize = 0;
    var rows: usize = 0;
    try requireReportForTest(std.mem.endsWith(u8, report, "\n"));
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Benchmark ")) headings += 1;
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        try requireReportForTest(line[line.len - 1] != ' ');
        const mean_at = std.mem.indexOf(u8, line, " ± ") orelse return error.BadReport;
        const min_at = std.mem.indexOf(u8, line, " … ") orelse return error.BadReport;
        try requireReportForTest(try reportColumnForTest(line, mean_at) == expected.mean_separator);
        try requireReportForTest(try reportColumnForTest(line, min_at) == expected.minmax_separator);
        try requireReportForTest(mean_at > 0 and line[mean_at - 1] != ' ');
        try requireReportForTest(min_at > 0 and line[min_at - 1] != ' ');
        if (std.mem.startsWith(u8, line, "  measurement ")) {
            headers += 1;
            try requireReportForTest(std.mem.endsWith(u8, line, if (expected.with_change) "95% range" else "outliers"));
        } else {
            var index = rows % expected.rows_per_command;
            if (expected.rows_per_command == 8 and index >= 3) index += 1;
            const name = names[index];
            try requireReportForTest(std.mem.startsWith(u8, line[2..], name));
            try requireReportForTest(line[2 + name.len] == ' ');
            rows += 1;
        }
    }
    try requireReportForTest(headings == expected.command_count);
    try requireReportForTest(headers == expected.command_count);
    try requireReportForTest(rows == expected.command_count * expected.rows_per_command);
    try checkSharedColumnsForTest(report, expected.command_count, expected.rows_per_command);
}

fn stripReportStylingForTest(input: []const u8, out: []u8, with_delta: bool) ![]const u8 {
    const allowed = [_]u8{ 0, 1, 2, 32, 33, 35, 36, 92, 93 };
    const header_codes = [_]u8{ 92, 0, 1, 0, 32, 0, 1, 36, 0, 1, 0, 35, 0, 1, 93, 0, 1, 0, 1, 0 };
    const value_codes = [_]u8{ 92, 2, 0, 32, 2, 0, 36, 2, 0, 35, 2, 0 };
    var codes: [32]u8 = undefined;
    var codes_len: usize = 0;
    var i: usize = 0;
    var o: usize = 0;
    var line_start: usize = 0;
    while (i < input.len) {
        if (input[i] == '\x1b') {
            var matched = false;
            for (allowed) |code| {
                var sequence: [8]u8 = undefined;
                const text = try std.fmt.bufPrint(&sequence, "\x1b[{d}m", .{code});
                if (std.mem.startsWith(u8, input[i..], text)) {
                    try requireReportForTest(codes_len < codes.len);
                    codes[codes_len] = code;
                    codes_len += 1;
                    i += text.len;
                    matched = true;
                    break;
                }
            }
            try requireReportForTest(matched);
            continue;
        }
        if (input[i] == '\n') {
            const line = out[line_start..o];
            if (std.mem.startsWith(u8, line, "  measurement ")) {
                const end: usize = if (with_delta) 20 else 16;
                try requireReportForTest(std.mem.eql(u8, codes[0..codes_len], header_codes[0..end]));
            } else if (std.mem.startsWith(u8, line, "  ")) {
                const with_range = codes_len == 19;
                try requireReportForTest(codes_len == @as(usize, if (!with_delta) 15 else if (with_range) 19 else 17));
                try requireReportForTest(std.mem.eql(u8, codes[0..12], &value_codes));
                try requireReportForTest(codes[12] == 2 or codes[12] == 33);
                const clear = with_delta and codes[14] == 1;
                const suffix: []const u8 = if (clear)
                    &.{ 0, 1, 0, 2, 0, 0 }
                else if (with_range)
                    &.{ 0, 2, 0, 2, 0, 0 }
                else if (with_delta)
                    &.{ 0, 2, 0, 0 }
                else
                    &.{ 0, 0 };
                try requireReportForTest(std.mem.eql(u8, codes[13..codes_len], suffix));
            } else if (std.mem.startsWith(u8, line, "Benchmark ")) {
                try requireReportForTest(std.mem.eql(u8, codes[0..codes_len], &.{ 1, 2, 0 }));
            } else try requireReportForTest(codes_len == 0);
            codes_len = 0;
            line_start = o + 1;
        }
        try requireReportForTest(o < out.len);
        out[o] = input[i];
        o += 1;
        i += 1;
    }
    try requireReportForTest(codes_len == 0 and line_start == o);
    return out[0..o];
}

test "[property] - [report output]: preserves columns and styling in twelve cases" {
    for (report_cases_for_test) |case| {
        var storage: [3]Command = undefined;
        const commands = try reportCommandsForTest(case.name, &storage);
        var plain: [8192]u8 = undefined;
        var ansi: [8192]u8 = undefined;
        var stripped: [8192]u8 = undefined;
        var plain_writer = Io.Writer.fixed(&plain);
        var ansi_writer = Io.Writer.fixed(&ansi);
        try printCommandResults(&plain_writer, .{ .writer = &plain_writer, .mode = .no_color }, commands);
        try printCommandResults(&ansi_writer, .{ .writer = &ansi_writer, .mode = .escape_codes }, commands);
        const text = plain_writer.buffered();
        try checkReportColumnsForTest(text, case);
        try std.testing.expectEqualStrings(text, try stripReportStylingForTest(ansi_writer.buffered(), &stripped, case.with_change));
        for (commands) |command| try std.testing.expect(std.mem.indexOf(u8, text, command.raw_cmd) != null);
        if (std.mem.eql(u8, case.name, "1")) {
            try std.testing.expectEqual(@as(usize, 32), std.mem.count(u8, text, "n/a"));
            try std.testing.expectEqual(@as(usize, 16), std.mem.count(u8, text, " ± n/a"));
            try std.testing.expect(std.mem.indexOf(u8, text, "Benchmark 2 (1 run, 1 failed):") != null);
        }
        if (std.mem.eql(u8, case.name, "zero")) try std.testing.expectEqual(@as(usize, 16), std.mem.count(u8, text, "n/a"));
        if (std.mem.eql(u8, case.name, "extreme")) {
            try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "18446744TB"));
            try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "5124096h"));
        }
    }
}

const ReportCellForTest = struct { start: usize, end: usize, separator: ?usize };

fn reportCellsForTest(line: []const u8, cells: *[6]ReportCellForTest) ![]const ReportCellForTest {
    var count: usize = 0;
    var byte: usize = 0;
    while (byte < line.len) {
        while (byte < line.len and line[byte] == ' ') byte += 1;
        var end = std.mem.indexOfPos(u8, line, byte, "  ") orelse line.len;
        const next = std.mem.indexOfNonePos(u8, line, end, " ") orelse line.len;
        if (next < line.len and line[next] == '(') end = std.mem.indexOfPos(u8, line, next, "  ") orelse line.len;
        try requireReportForTest(count < cells.len and end > byte and line[end - 1] != ' ');
        const text = line[byte..end];
        const separator = std.mem.indexOf(u8, text, " ± ") orelse std.mem.indexOf(u8, text, " … ");
        cells[count] = .{
            .start = try reportColumnForTest(line, byte),
            .end = try reportColumnForTest(line, end),
            .separator = if (separator) |at| try reportColumnForTest(line, byte + at) else null,
        };
        count += 1;
        byte = end;
    }
    return cells[0..count];
}

fn checkSharedColumnsForTest(report: []const u8, command_count: usize, rows_per_command: usize) !void {
    const no_column = std.math.maxInt(usize);
    var header: ?[6]ReportCellForTest = null;
    var starts: [6]usize = @splat(no_column);
    var ends: [6]usize = @splat(0);
    var range_separator: ?usize = null;
    var line_count: usize = 0;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        try requireReportForTest(line[2] != ' ' and line[line.len - 1] != ' ');
        line_count += 1;
        var storage: [6]ReportCellForTest = undefined;
        const cells = try reportCellsForTest(line, &storage);
        const is_header = std.mem.startsWith(u8, line, "  measurement ");
        if (header == null) {
            try requireReportForTest(is_header and cells.len == @as(usize, if (command_count > 1) 6 else 4));
            header = storage;
        }
        try requireReportForTest(cells.len >= @as(usize, if (command_count > 1) 5 else 4));
        try requireReportForTest(command_count > 1 or cells.len == 4);
        for ([_]usize{ 1, 2 }) |i| try requireReportForTest(cells[i].separator.? == header.?[i].separator.?);
        for (cells, 0..) |cell, i| {
            if (i == 0) try requireReportForTest(cell.start == header.?[i].start);
            if (i == 3 or i == 4) try requireReportForTest(cell.end == header.?[i].end);
            starts[i] = @min(starts[i], cell.start);
            ends[i] = @max(ends[i], cell.end);
        }
        if (cells.len < 6 or is_header) continue;
        if (cells[5].separator) |separator| {
            try requireReportForTest(separator == range_separator orelse separator);
            range_separator = separator;
        } else try requireReportForTest(cells[5].start == header.?[5].start);
    }
    try requireReportForTest(line_count == command_count * (rows_per_command + 1));
    for (1..@as(usize, if (command_count > 1) 6 else 4)) |i| {
        try requireReportForTest(starts[i] == ends[i - 1] + col_gap);
    }
}

fn randomValueForTest(random: std.Random) u64 {
    const edges = [_]u64{ 0, 1, 9, 10, 99, 100, 994, 995, 999, 1000, 1023, 1024, 9994, 9995, 9999, 99_949, 99_950, 999_499, 999_500, 59_999_999_999, 60_000_000_000, std.math.maxInt(u64) };
    if (random.boolean()) return edges[random.uintLessThan(usize, edges.len)];
    return random.int(u64) >> random.int(u6);
}

fn randomChangeForTest(random: std.Random, count: u64) ?Change {
    if (count < 2 or random.uintLessThan(u8, 6) == 0) return null;
    const spread: f64 = if (random.boolean()) 0.05 else 40;
    var logs: [3]f64 = undefined;
    for (&logs) |*log| log.* = (random.float(f64) - 0.5) * spread;
    std.mem.sort(f64, &logs, {}, std.sort.asc(f64));
    const range: Change.Range = .{ .low = std.math.expm1(logs[0]), .high = std.math.expm1(logs[2]) };
    return .{ .center = std.math.expm1(logs[1]), .range = if (count < stats.min_rounds_for_range) null else range };
}

test "[property] - [report output]: keeps every column aligned and tight for random results" {
    var prng = std.Random.DefaultPrng.init(0x7a656272);
    const random = prng.random();
    const names = [_][]const u8{ "a", "./tool --flag 'x y'", "µ … ± wide", "", "a  b" };
    for (0..400) |_| {
        const counts = [_]u64{ 1, 2, 5, 6, 7, 99, 100, 10_000 };
        const count = counts[random.uintLessThan(usize, counts.len)];
        var commands: [5]Command = undefined;
        const used = commands[0 .. 1 + random.uintLessThan(usize, commands.len)];
        const no_major_faults = random.boolean();
        for (used, 0..) |*command, i| {
            command.* = .{
                .raw_cmd = names[i],
                .argv = &.{},
                .measurements = undefined,
                .sample_count = @intCast(count),
                .failed_sample_count = random.uintAtMost(u64, count),
                .changes = if (i == 0) null else .{},
            };
            inline for (comptime std.meta.fieldNames(Command.Measurements)) |field| {
                const hidden = no_major_faults and comptime std.mem.eql(u8, field, "major_faults");
                const low = if (hidden) 0 else randomValueForTest(random);
                const high = if (hidden) 0 else @max(low, randomValueForTest(random));
                @field(command.measurements, field) = reportMeasurementForTest(
                    measurementFieldMeta(field).unit,
                    @as(f64, @floatFromInt(low)) / 2 + @as(f64, @floatFromInt(high)) / 2,
                    @as(f64, @floatFromInt(randomValueForTest(random))) / 3,
                    low,
                    high,
                    random.uintAtMost(u64, count),
                    count,
                );
                if (i > 0) @field(command.changes.?, field) = randomChangeForTest(random, count);
            }
        }
        const rows: usize = if (anyCommandHasMajorFaults(used)) 9 else 8;
        var plain: [16384]u8 = undefined;
        var ansi: [16384]u8 = undefined;
        var stripped: [16384]u8 = undefined;
        var plain_writer = Io.Writer.fixed(&plain);
        var ansi_writer = Io.Writer.fixed(&ansi);
        try printCommandResults(&plain_writer, .{ .writer = &plain_writer, .mode = .no_color }, used);
        try printCommandResults(&ansi_writer, .{ .writer = &ansi_writer, .mode = .escape_codes }, used);
        const text = plain_writer.buffered();
        checkSharedColumnsForTest(text, used.len, rows) catch |err| {
            std.debug.print("{s}\n", .{text});
            return err;
        };
        try std.testing.expectEqualStrings(text, try stripReportStylingForTest(ansi_writer.buffered(), &stripped, used.len > 1));

        const row = std.mem.indexOf(u8, text, "  cpu_cycles").? + "  cpu_cycles".len;
        var shifted: [16384]u8 = undefined;
        const moved = try std.fmt.bufPrint(&shifted, "{s} {s}", .{ text[0..row], text[row..] });
        try std.testing.expectError(error.BadReport, checkSharedColumnsForTest(moved, used.len, rows));
    }
}

test "[failure] - [report output]: rejects padding, row, and styling mutations" {
    const expected = ExpectedReportsForTest.ab;
    const case = report_cases_for_test[2];
    var changed: [8192]u8 = undefined;
    var writer = Io.Writer.fixed(&changed);
    const separator = std.mem.indexOf(u8, expected, " ± ").?;
    try writer.print("{s} {s}", .{ expected[0..separator], expected[separator..] });
    try std.testing.expectError(error.BadReport, checkReportColumnsForTest(writer.buffered(), case));

    const row_start = std.mem.indexOf(u8, expected, "  wall_time").?;
    const row_end = std.mem.indexOfScalarPos(u8, expected, row_start, '\n').? + 1;
    writer = .fixed(&changed);
    try writer.print("{s}{s}", .{ expected[0..row_start], expected[row_end..] });
    try std.testing.expectError(error.BadReport, checkReportColumnsForTest(writer.buffered(), case));

    const second = std.mem.indexOf(u8, expected, "Benchmark 2").?;
    const second_table = std.mem.indexOfScalarPos(u8, expected, second, '\n').? + 1;
    writer = .fixed(&changed);
    try writer.print("{s} {s}", .{ expected[0..second_table], expected[second_table..] });
    try std.testing.expectError(error.BadReport, checkReportColumnsForTest(writer.buffered(), case));

    var storage: [3]Command = undefined;
    var colored: [8192]u8 = undefined;
    var stripped: [8192]u8 = undefined;
    var color_writer = Io.Writer.fixed(&colored);
    try printCommandResults(&color_writer, .{ .writer = &color_writer, .mode = .escape_codes }, try reportCommandsForTest("ab", &storage));
    const ansi = color_writer.buffered();
    const reset = std.mem.indexOf(u8, ansi, "\x1b[0m").?;
    writer = .fixed(&changed);
    try writer.print("{s}{s}", .{ ansi[0..reset], ansi[reset + 4 ..] });
    try std.testing.expectError(error.BadReport, stripReportStylingForTest(writer.buffered(), &stripped, true));
    try std.testing.expectError(error.BadReport, stripReportStylingForTest("\x1b[2J", &stripped, true));
}
