//! Starts programs with everything prepared beforehand.
//!
//! fork and exec belong to the measured time of a program. Copying its arguments and
//! environment and searching PATH do not, so they happen once, before the first run.
//! The child is a plain fork. vfork is faster, but the child would then run in zebrac's
//! own memory, and Linux would report that memory as the peak RSS of the program.
//! A start that fails leaves its error in a shared page. The parent reads it after the
//! child has ended, so it wakes up once per run and not a second time beside the program.
//! With an input file, every run gets it opened anew, so each one reads all of it.
//! A program gets SIGTERM when zebrac ends before it, however zebrac ended.
//! Between fork and exec, the child makes system calls only.

const std = @import("std");
const linux = std.os.linux;
const fd_t = std.posix.fd_t;

pub const default_search_path = "/usr/local/bin:/bin/:/usr/bin";

pub const StartError = error{
    AccessDenied,
    FileBusy,
    FileNotFound,
    FileSystem,
    InputNotReadable,
    InvalidExe,
    IsDir,
    NameTooLong,
    NotDir,
    PermissionDenied,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemResources,
    Unexpected,
};

pub const Program = struct {
    argv: [:null]const ?[*:0]const u8 = &.{},
    paths: []const [*:0]const u8 = &.{},

    pub fn prepare(
        arena: std.mem.Allocator,
        argv: []const []const u8,
        search_path: []const u8,
    ) std.mem.Allocator.Error!Program {
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, argv_z) |arg, *arg_z| arg_z.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
        const name = argv[0];
        if (std.mem.findScalar(u8, name, '/') != null) {
            const paths = try arena.alloc([*:0]const u8, 1);
            paths[0] = argv_z[0].?;
            return .{ .argv = argv_z, .paths = paths };
        }

        var paths: std.ArrayList([*:0]const u8) = .empty;
        var folders = std.mem.tokenizeScalar(u8, search_path, ':');
        while (folders.next()) |folder| {
            try paths.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ folder, name }, 0)).ptr);
        }
        return .{ .argv = argv_z, .paths = fromFirstExecutable(paths.items) };
    }

    fn fromFirstExecutable(paths: []const [*:0]const u8) []const [*:0]const u8 {
        for (paths, 0..) |path, i| {
            if (linux.errno(linux.access(path, linux.X_OK)) == .SUCCESS) return paths[i..];
        }
        return paths;
    }
};

pub const Streams = struct {
    input: ?fd_t = null,
    stderr: ?[2]fd_t = null,

    fn closeChildEnds(self: Streams) void {
        if (self.input) |fd| _ = linux.close(fd);
        if (self.stderr) |pipe| _ = linux.close(pipe[1]);
    }
};

pub const Launcher = struct {
    environment: [*:null]const ?[*:0]const u8,
    input_path: ?[*:0]const u8 = null,
    zebrac_pid: linux.pid_t,
    null_fd: fd_t,
    failure: *u32,

    pub fn init(environment: [*:null]const ?[*:0]const u8) StartError!Launcher {
        const null_fd = try openAboveStreams("/dev/null", .RDWR);
        errdefer _ = linux.close(null_fd);
        const page = std.posix.mmap(
            null,
            std.heap.page_size_min,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.SystemResources;
        return .{
            .environment = environment,
            .zebrac_pid = linux.getpid(),
            .null_fd = null_fd,
            .failure = @ptrCast(page.ptr),
        };
    }

    pub fn deinit(self: *Launcher) void {
        const page: *align(std.heap.page_size_min) [std.heap.page_size_min]u8 = @ptrCast(@alignCast(self.failure));
        std.posix.munmap(page);
        _ = linux.close(self.null_fd);
        self.* = undefined;
    }

    pub fn openStreams(self: *const Launcher, pipe_stderr: bool) StartError!Streams {
        var streams: Streams = .{};
        if (self.input_path) |path| {
            streams.input = openAboveStreams(path, .RDONLY) catch return error.InputNotReadable;
        }
        errdefer streams.closeChildEnds();
        if (pipe_stderr) {
            var pipe: [2]fd_t = undefined;
            try check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
            for (&pipe) |*end| end.* = try moveAboveStreams(end.*);
            streams.stderr = pipe;
        }
        return streams;
    }

    pub fn start(self: *Launcher, program: *const Program, streams: Streams) StartError!linux.pid_t {
        defer streams.closeChildEnds();
        errdefer if (streams.stderr) |pipe| {
            _ = linux.close(pipe[0]);
        };
        @atomicStore(u32, self.failure, 0, .monotonic);
        const rc = linux.fork();
        if (rc == 0) self.becomeProgram(program, streams);
        try check(rc);
        return @intCast(rc);
    }

    pub fn failureOfEndedChild(self: *const Launcher) ?StartError {
        const value = @atomicLoad(u32, self.failure, .monotonic);
        return if (value == 0) null else startError(@enumFromInt(value));
    }

    fn becomeProgram(self: *Launcher, program: *const Program, streams: Streams) noreturn {
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
        if (linux.getppid() != self.zebrac_pid) linux.exit_group(127);
        const last = self.execute(program, streams);
        @atomicStore(u32, self.failure, @intFromEnum(last), .monotonic);
        linux.exit_group(127);
    }

    fn execute(self: *Launcher, program: *const Program, streams: Streams) linux.E {
        const stderr_fd = if (streams.stderr) |pipe| pipe[1] else self.null_fd;
        for ([_]?fd_t{ streams.input, self.null_fd, stderr_fd }, 0..) |source, stream| {
            const fd = source orelse continue;
            const errno = linux.errno(linux.dup2(fd, @intCast(stream)));
            if (errno != .SUCCESS) return errno;
        }
        var denied = false;
        var last: linux.E = .NOENT;
        for (program.paths) |path| {
            last = linux.errno(linux.execve(path, program.argv.ptr, self.environment));
            switch (last) {
                .ACCES => denied = true,
                .NOENT, .NOTDIR => {},
                else => return last,
            }
        }
        return if (denied) .ACCES else last;
    }
};

fn openAboveStreams(path: [*:0]const u8, mode: std.posix.ACCMODE) StartError!fd_t {
    const opened = linux.open(path, .{ .ACCMODE = mode, .CLOEXEC = true }, 0);
    try check(opened);
    return moveAboveStreams(@intCast(opened));
}

fn moveAboveStreams(fd: fd_t) StartError!fd_t {
    if (fd > linux.STDERR_FILENO) return fd;
    defer _ = linux.close(fd);
    const moved = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, linux.STDERR_FILENO + 1);
    try check(moved);
    return @intCast(moved);
}

fn check(rc: usize) StartError!void {
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) return startError(errno);
}

fn startError(errno: linux.E) StartError {
    return switch (errno) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .INVAL, .NOEXEC, .LIBBAD => error.InvalidExe,
        .IO, .LOOP => error.FileSystem,
        .NAMETOOLONG => error.NameTooLong,
        .TXTBSY => error.FileBusy,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .@"2BIG", .NOMEM, .AGAIN => error.SystemResources,
        else => error.Unexpected,
    };
}

// --- Tests ---

const environment_for_test: [:null]const ?[*:0]const u8 = &.{ "PATH=/usr/bin:/bin", "ZEBRAC_TEST=a b" };

fn exitStatusForTest(launcher: *Launcher, argv: []const []const u8, streams: Streams, search_path: []const u8) !u32 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try Program.prepare(arena.allocator(), argv, search_path);
    const pid = try launcher.start(&program, streams);
    var status: u32 = undefined;
    while (linux.errno(linux.wait4(pid, @ptrCast(&status), 0, null)) == .INTR) {}
    if (launcher.failureOfEndedChild()) |err| return err;
    return linux.W.EXITSTATUS(status);
}

test "[integration] - [program start]: passes arguments and environment and returns the exit status" {
    var launcher = try Launcher.init(environment_for_test.ptr);
    defer launcher.deinit();
    const script = "test \"$1\" = \"x  y\" && test -z \"$2\" && test $# = 2 && test \"$ZEBRAC_TEST\" = \"a b\" && exit 7";
    const argv = [_][]const u8{ "sh", "-c", script, "name", "x  y", "" };
    try std.testing.expectEqual(@as(u32, 7), try exitStatusForTest(&launcher, &argv, .{}, "/nowhere:/usr/bin:/bin"));
}

test "[integration] - [program start]: gives the child null output, the stderr pipe, and nothing else" {
    var launcher = try Launcher.init(environment_for_test.ptr);
    defer launcher.deinit();
    try std.testing.expect(launcher.null_fd > linux.STDERR_FILENO);
    const streams = try launcher.openStreams(true);
    const pipe = streams.stderr.?;
    defer _ = linux.close(pipe[0]);
    const script = "echo lost; output=$(readlink /proc/$$/fd/1); echo $output >&2; test -e /proc/$$/fd/$1 && echo leak >&2; exit 0";
    var digits: [12]u8 = undefined;
    const null_fd = try std.fmt.bufPrint(&digits, "{d}", .{launcher.null_fd});
    const status = try exitStatusForTest(&launcher, &.{ "/bin/sh", "-c", script, "name", null_fd }, streams, "");
    var text: [64]u8 = undefined;
    const length = try std.posix.read(pipe[0], &text);
    try std.testing.expectEqual(@as(u32, 0), status);
    try std.testing.expectEqualStrings("/dev/null\n", text[0..length]);
}

test "[edge] - [program start]: closed standard streams do not cost the program its error text" {
    const tester = linux.fork();
    if (tester == 0) {
        var launcher = Launcher.init(environment_for_test.ptr) catch linux.exit_group(1);
        for (0..3) |stream| _ = linux.close(@intCast(stream));
        const streams = launcher.openStreams(true) catch linux.exit_group(2);
        const pipe = streams.stderr.?;
        for (pipe) |end| if (end <= linux.STDERR_FILENO) linux.exit_group(3);
        const status = exitStatusForTest(&launcher, &.{ "/bin/sh", "-c", "echo reason >&2; exit 7" }, streams, "") catch linux.exit_group(4);
        var text: [16]u8 = undefined;
        const length = std.posix.read(pipe[0], &text) catch linux.exit_group(5);
        linux.exit_group(if (status == 7 and std.mem.eql(u8, text[0..length], "reason\n")) 0 else 6);
    }
    try check(tester);
    var status: u32 = undefined;
    while (linux.errno(linux.wait4(@intCast(tester), @ptrCast(&status), 0, null)) == .INTR) {}
    try std.testing.expect(linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(status));
}

test "[integration] - [program input]: every start reads the whole file, whatever the last one left" {
    var launcher = try Launcher.init(environment_for_test.ptr);
    defer launcher.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = "one\ntwo\nthree\n" });
    var path_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/input", .{tmp.sub_path}, 0);
    launcher.input_path = path.ptr;
    for ([_][]const u8{ "exit $(wc -l)", "read first; exit 3", "exit $(wc -l)" }) |script| {
        const streams = try launcher.openStreams(false);
        try std.testing.expectEqual(@as(u32, 3), try exitStatusForTest(&launcher, &.{ "/bin/sh", "-c", script }, streams, ""));
    }
    launcher.input_path = "/no/such/input";
    try std.testing.expectError(error.InputNotReadable, launcher.openStreams(true));
}

test "[integration] - [program start]: a program ends when the process that started it is gone" {
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)));
    defer _ = linux.prctl(@intFromEnum(linux.PR.SET_CHILD_SUBREAPER), 0, 0, 0, 0);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try Program.prepare(arena.allocator(), &.{ "sleep", "60" }, "/usr/bin:/bin");
    var pipe: [2]fd_t = undefined;
    try check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer _ = linux.close(pipe[0]);
    const starter = linux.fork();
    if (starter == 0) {
        var launcher = Launcher.init(environment_for_test.ptr) catch linux.exit_group(1);
        const pid = launcher.start(&program, .{}) catch linux.exit_group(1);
        _ = linux.write(pipe[1], std.mem.asBytes(&pid), @sizeOf(linux.pid_t));
        linux.exit_group(0);
    }
    _ = linux.close(pipe[1]);
    try check(starter);
    var status: u32 = undefined;
    while (linux.errno(linux.wait4(@intCast(starter), @ptrCast(&status), 0, null)) == .INTR) {}
    var pid: linux.pid_t = undefined;
    try std.testing.expectEqual(@sizeOf(linux.pid_t), try std.posix.read(pipe[0], std.mem.asBytes(&pid)));
    while (linux.errno(linux.wait4(pid, @ptrCast(&status), 0, null)) == .INTR) {}
    const ended_by_signal = linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == .TERM;
    const never_became_the_program = linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 127;
    try std.testing.expect(ended_by_signal or never_became_the_program);
}

test "[failure] - [program start]: reports why a program did not start, and forgets it for the next one" {
    var launcher = try Launcher.init(environment_for_test.ptr);
    defer launcher.deinit();
    const cases = [_]struct { name: []const u8, search_path: []const u8 = "", want: StartError }{
        .{ .name = "/no/such/program", .want = error.FileNotFound },
        .{ .name = "no-such-program", .search_path = "/usr/bin:/bin", .want = error.FileNotFound },
        .{ .name = "no-such-program", .want = error.FileNotFound },
        .{ .name = "/etc/passwd", .want = error.AccessDenied },
        .{ .name = "passwd", .search_path = "/etc:/nowhere", .want = error.AccessDenied },
        .{ .name = "/etc", .want = error.AccessDenied },
        .{ .name = "/etc/passwd/x", .want = error.NotDir },
    };
    for (cases) |c| {
        try std.testing.expectError(c.want, exitStatusForTest(&launcher, &.{c.name}, .{}, c.search_path));
        try std.testing.expectEqual(@as(u32, 0), try exitStatusForTest(&launcher, &.{"/bin/true"}, .{}, ""));
    }
}

test "[unit] - [program start]: searches PATH once and keeps the later folders" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try Program.prepare(arena.allocator(), &.{ "sh", "-c" }, "/nowhere::/etc:/bin:/usr/bin");
    try std.testing.expectEqual(@as(usize, 2), program.paths.len);
    try std.testing.expectEqualStrings("/bin/sh", std.mem.span(program.paths[0]));
    try std.testing.expectEqualStrings("/usr/bin/sh", std.mem.span(program.paths[1]));
    try std.testing.expectEqualStrings("sh", std.mem.span(program.argv[0].?));
    const direct = try Program.prepare(arena.allocator(), &.{"./sh"}, "/bin");
    try std.testing.expectEqual(@as(usize, 1), direct.paths.len);
    try std.testing.expectEqualStrings("./sh", std.mem.span(direct.paths[0]));
}
