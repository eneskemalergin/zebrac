//! Starts programs with everything prepared beforehand.
//!
//! fork and exec belong to the measured time of a program. Copying its arguments and
//! environment and searching PATH do not, so they happen once, before the first run.
//! The child is a plain fork. vfork is faster, but the child would then run in zebrac's
//! own memory, and Linux would report that memory as the peak RSS of the program.
//! A start that fails leaves its error in a shared page. The parent reads it after the
//! child has ended, so it wakes up once per run and not a second time beside the program.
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

pub const Launcher = struct {
    environment: [*:null]const ?[*:0]const u8,
    null_fd: fd_t,
    failure: *u32,

    pub fn init(environment: [*:null]const ?[*:0]const u8) StartError!Launcher {
        const opened = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        try check(opened);
        defer _ = linux.close(@intCast(opened));
        const null_fd = linux.fcntl(@intCast(opened), linux.F.DUPFD_CLOEXEC, linux.STDERR_FILENO + 1);
        try check(null_fd);
        errdefer _ = linux.close(@intCast(null_fd));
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
            .null_fd = @intCast(null_fd),
            .failure = @ptrCast(page.ptr),
        };
    }

    pub fn deinit(self: *Launcher) void {
        const page: *align(std.heap.page_size_min) [std.heap.page_size_min]u8 = @ptrCast(@alignCast(self.failure));
        std.posix.munmap(page);
        _ = linux.close(self.null_fd);
        self.* = undefined;
    }

    pub fn start(self: *Launcher, program: *const Program, stderr_fd: ?fd_t) StartError!linux.pid_t {
        @atomicStore(u32, self.failure, 0, .monotonic);
        const rc = linux.fork();
        try check(rc);
        if (rc == 0) self.becomeProgram(program, stderr_fd orelse self.null_fd);
        return @intCast(rc);
    }

    pub fn failureOfEndedChild(self: *const Launcher) ?StartError {
        const value = @atomicLoad(u32, self.failure, .monotonic);
        return if (value == 0) null else startError(@enumFromInt(value));
    }

    fn becomeProgram(self: *Launcher, program: *const Program, stderr_fd: fd_t) noreturn {
        const last = self.execute(program, stderr_fd);
        @atomicStore(u32, self.failure, @intFromEnum(last), .monotonic);
        linux.exit_group(127);
    }

    fn execute(self: *Launcher, program: *const Program, stderr_fd: fd_t) linux.E {
        for ([_][2]fd_t{ .{ self.null_fd, linux.STDOUT_FILENO }, .{ stderr_fd, linux.STDERR_FILENO } }) |pair| {
            const errno = linux.errno(linux.dup2(pair[0], pair[1]));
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

fn exitStatusForTest(launcher: *Launcher, argv: []const []const u8, stderr_fd: ?fd_t, search_path: []const u8) !u32 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try Program.prepare(arena.allocator(), argv, search_path);
    const pid = try launcher.start(&program, stderr_fd);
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
    try std.testing.expectEqual(@as(u32, 7), try exitStatusForTest(&launcher, &argv, null, "/nowhere:/usr/bin:/bin"));
}

test "[integration] - [program start]: gives the child null output, the stderr pipe, and nothing else" {
    var launcher = try Launcher.init(environment_for_test.ptr);
    defer launcher.deinit();
    try std.testing.expect(launcher.null_fd > linux.STDERR_FILENO);
    var pipe: [2]fd_t = undefined;
    try check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer _ = linux.close(pipe[0]);
    const script = "echo lost; output=$(readlink /proc/$$/fd/1); echo $output >&2; test -e /proc/$$/fd/$1 && echo leak >&2; exit 0";
    var digits: [12]u8 = undefined;
    const null_fd = try std.fmt.bufPrint(&digits, "{d}", .{launcher.null_fd});
    const status = try exitStatusForTest(&launcher, &.{ "/bin/sh", "-c", script, "name", null_fd }, pipe[1], "");
    _ = linux.close(pipe[1]);
    var text: [64]u8 = undefined;
    const length = try std.posix.read(pipe[0], &text);
    try std.testing.expectEqual(@as(u32, 0), status);
    try std.testing.expectEqualStrings("/dev/null\n", text[0..length]);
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
        try std.testing.expectError(c.want, exitStatusForTest(&launcher, &.{c.name}, null, c.search_path));
        try std.testing.expectEqual(@as(u32, 0), try exitStatusForTest(&launcher, &.{"/bin/true"}, null, ""));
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
