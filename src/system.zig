//! Everything zprov does to observe (and later change) the machine goes
//! through `System`, so checks can be tested against `FakeSystem`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { file, directory, symlink, other };

pub const Info = struct {
    kind: Kind,
    /// Permission bits (including setuid/setgid/sticky).
    mode: u12,
};

pub const Owner = struct {
    user: []const u8,
    group: []const u8,
};

pub const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

pub const RunOptions = struct {
    cwd: ?[]const u8 = null,
    /// Added to (or overriding) the process environment.
    env: []const EnvVar = &.{},
};

pub const RunResult = struct {
    /// Exit code, or null when the process was killed by a signal.
    code: ?u8,
    stdout: []const u8,
    stderr: []const u8,

    pub fn ok(r: RunResult) bool {
        return r.code == 0;
    }
};

pub const Error = error{
    /// An unexpected failure; `System.last_error` describes it.
    SystemError,
} || Allocator.Error;

pub const System = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        readFile: *const fn (*anyopaque, Allocator, []const u8) Error!?[]const u8,
        info: *const fn (*anyopaque, []const u8) Error!?Info,
        readLink: *const fn (*anyopaque, Allocator, []const u8) Error!?[]const u8,
        owner: *const fn (*anyopaque, Allocator, []const u8) Error!?Owner,
        run: *const fn (*anyopaque, Allocator, []const []const u8, RunOptions) Error!RunResult,
        lastError: *const fn (*anyopaque) []const u8,
    };

    /// File content, or null when it does not exist.
    pub fn readFile(s: System, arena: Allocator, path: []const u8) Error!?[]const u8 {
        return s.vtable.readFile(s.ptr, arena, path);
    }

    /// Metadata of `path` itself (symlinks are not followed), or null.
    pub fn info(s: System, path: []const u8) Error!?Info {
        return s.vtable.info(s.ptr, path);
    }

    /// Target of a symlink, or null when `path` is not one.
    pub fn readLink(s: System, arena: Allocator, path: []const u8) Error!?[]const u8 {
        return s.vtable.readLink(s.ptr, arena, path);
    }

    /// Owner and group names, or null when `path` does not exist.
    pub fn owner(s: System, arena: Allocator, path: []const u8) Error!?Owner {
        return s.vtable.owner(s.ptr, arena, path);
    }

    /// Run a program. A program that cannot be started yields exit code 127.
    pub fn run(s: System, arena: Allocator, argv: []const []const u8, options: RunOptions) Error!RunResult {
        return s.vtable.run(s.ptr, arena, argv, options);
    }

    /// Run a command line through `/bin/sh -c`.
    pub fn shell(s: System, arena: Allocator, command: []const u8, options: RunOptions) Error!RunResult {
        return s.run(arena, &.{ "/bin/sh", "-c", command }, options);
    }

    pub fn lastError(s: System) []const u8 {
        return s.vtable.lastError(s.ptr);
    }
};

/// Replace a leading `~` or `~/` with `home`.
pub fn expandHome(arena: Allocator, path: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, path, "~")) return home;
    if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.join(arena, &.{ home, path[2..] });
    return path;
}

// ---------------------------------------------------------------------------
// The real machine

pub const RealSystem = struct {
    io: Io,
    environ: *const std.process.Environ.Map,
    gpa: Allocator,
    last_error: []const u8 = "",
    error_buf: [512]u8 = undefined,

    pub fn system(r: *RealSystem) System {
        return .{ .ptr = r, .vtable = &.{
            .readFile = readFile,
            .info = info,
            .readLink = readLink,
            .owner = owner,
            .run = run,
            .lastError = lastError,
        } };
    }

    fn self(ptr: *anyopaque) *RealSystem {
        return @ptrCast(@alignCast(ptr));
    }

    fn fail(r: *RealSystem, comptime fmt: []const u8, args: anytype) Error {
        r.last_error = std.fmt.bufPrint(&r.error_buf, fmt, args) catch "error message too long";
        return error.SystemError;
    }

    fn readFile(ptr: *anyopaque, arena: Allocator, path: []const u8) Error!?[]const u8 {
        const r = self(ptr);
        return Io.Dir.cwd().readFileAlloc(r.io, path, arena, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("cannot read '{s}': {t}", .{ path, err }),
        };
    }

    fn info(ptr: *anyopaque, path: []const u8) Error!?Info {
        const r = self(ptr);
        const st = Io.Dir.cwd().statFile(r.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return r.fail("cannot inspect '{s}': {t}", .{ path, err }),
        };
        return .{
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                .sym_link => .symlink,
                else => .other,
            },
            .mode = @truncate(st.permissions.toMode() & 0o7777),
        };
    }

    fn readLink(ptr: *anyopaque, arena: Allocator, path: []const u8) Error!?[]const u8 {
        const r = self(ptr);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(r.io, path, &buf) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NotLink => return null,
            else => return r.fail("cannot read link '{s}': {t}", .{ path, err }),
        };
        return try arena.dupe(u8, buf[0..n]);
    }

    fn owner(ptr: *anyopaque, arena: Allocator, path: []const u8) Error!?Owner {
        // std.Io's Stat has no owner; ask stat(1), whose flags differ
        // between BSD (macOS) and GNU.
        const argv: []const []const u8 = if (builtin.os.tag == .macos)
            &.{ "stat", "-f", "%Su %Sg", path }
        else
            &.{ "stat", "-c", "%U %G", path };
        const res = try run(ptr, arena, argv, .{});
        if (!res.ok()) return null;
        const line = std.mem.trim(u8, res.stdout, " \n");
        const space = std.mem.findScalar(u8, line, ' ') orelse return self(ptr).fail("unexpected stat output '{s}'", .{line});
        return .{ .user = line[0..space], .group = line[space + 1 ..] };
    }

    fn run(ptr: *anyopaque, arena: Allocator, argv: []const []const u8, options: RunOptions) Error!RunResult {
        const r = self(ptr);
        var env_map: ?std.process.Environ.Map = null;
        if (options.env.len > 0) {
            env_map = try r.environ.clone(arena);
            for (options.env) |v| try env_map.?.put(v.name, v.value);
        }
        const res = std.process.run(arena, r.io, .{
            .argv = argv,
            .cwd = if (options.cwd) |c| .{ .path = c } else .inherit,
            .environ_map = if (env_map) |*m| m else null,
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(16 * 1024 * 1024),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return .{ .code = 127, .stdout = "", .stderr = try std.fmt.allocPrint(arena, "command not found: {s}", .{argv[0]}) },
            else => return r.fail("cannot run '{s}': {t}", .{ argv[0], err }),
        };
        return .{
            .code = switch (res.term) {
                .exited => |code| code,
                else => null,
            },
            .stdout = res.stdout,
            .stderr = res.stderr,
        };
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        return self(ptr).last_error;
    }
};

// ---------------------------------------------------------------------------
// A machine in memory, for tests

pub const FakeSystem = struct {
    files: []const File = &.{},
    commands: []const Command = &.{},
    /// Every command run, as argv joined by spaces.
    ran: std.ArrayList([]const u8) = .empty,
    arena: Allocator,

    pub const File = struct {
        path: []const u8,
        kind: Kind = .file,
        content: []const u8 = "",
        mode: u12 = 0o644,
        target: []const u8 = "",
        user: []const u8 = "me",
        group: []const u8 = "staff",
    };

    /// A canned result for a command, matched on its argv joined by spaces.
    pub const Command = struct {
        argv: []const u8,
        code: u8 = 0,
        stdout: []const u8 = "",
    };

    pub fn system(f: *FakeSystem) System {
        return .{ .ptr = f, .vtable = &.{
            .readFile = readFile,
            .info = info,
            .readLink = readLink,
            .owner = owner,
            .run = run,
            .lastError = lastError,
        } };
    }

    fn self(ptr: *anyopaque) *FakeSystem {
        return @ptrCast(@alignCast(ptr));
    }

    fn find(f: *FakeSystem, path: []const u8) ?File {
        for (f.files) |file| if (std.mem.eql(u8, file.path, path)) return file;
        return null;
    }

    fn readFile(ptr: *anyopaque, _: Allocator, path: []const u8) Error!?[]const u8 {
        const file = self(ptr).find(path) orelse return null;
        return if (file.kind == .file) file.content else null;
    }

    fn info(ptr: *anyopaque, path: []const u8) Error!?Info {
        const file = self(ptr).find(path) orelse return null;
        return .{ .kind = file.kind, .mode = file.mode };
    }

    fn readLink(ptr: *anyopaque, _: Allocator, path: []const u8) Error!?[]const u8 {
        const file = self(ptr).find(path) orelse return null;
        return if (file.kind == .symlink) file.target else null;
    }

    fn owner(ptr: *anyopaque, _: Allocator, path: []const u8) Error!?Owner {
        const file = self(ptr).find(path) orelse return null;
        return .{ .user = file.user, .group = file.group };
    }

    fn run(ptr: *anyopaque, _: Allocator, argv: []const []const u8, _: RunOptions) Error!RunResult {
        const f = self(ptr);
        const joined = try std.mem.join(f.arena, " ", argv);
        try f.ran.append(f.arena, joined);
        for (f.commands) |c| {
            if (std.mem.eql(u8, c.argv, joined)) return .{ .code = c.code, .stdout = c.stdout, .stderr = "" };
        }
        return .{ .code = 127, .stdout = "", .stderr = "command not found" };
    }

    fn lastError(_: *anyopaque) []const u8 {
        return "";
    }
};

const testing = std.testing;

test "expand home" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/home/me", try expandHome(a, "~", "/home/me"));
    try testing.expectEqualStrings("/home/me/.gitconfig", try expandHome(a, "~/.gitconfig", "/home/me"));
    try testing.expectEqualStrings("/etc/hosts", try expandHome(a, "/etc/hosts", "/home/me"));
    try testing.expectEqualStrings("~other/x", try expandHome(a, "~other/x", "/home/me"));
}

test "fake system" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeSystem = .{
        .arena = arena.allocator(),
        .files = &.{
            .{ .path = "/a", .content = "hello" },
            .{ .path = "/l", .kind = .symlink, .target = "/a" },
        },
        .commands = &.{.{ .argv = "brew list git", .stdout = "git" }},
    };
    const s = fake.system();
    try testing.expectEqualStrings("hello", (try s.readFile(arena.allocator(), "/a")).?);
    try testing.expect(try s.readFile(arena.allocator(), "/missing") == null);
    try testing.expectEqual(Kind.symlink, (try s.info("/l")).?.kind);
    try testing.expectEqualStrings("/a", (try s.readLink(arena.allocator(), "/l")).?);
    try testing.expect((try s.run(arena.allocator(), &.{ "brew", "list", "git" }, .{})).ok());
    try testing.expectEqual(@as(?u8, 127), (try s.run(arena.allocator(), &.{"nope"}, .{})).code);
    try testing.expectEqual(@as(usize, 2), fake.ran.items.len);
}

test "real system on this machine" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    var real: RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    const s = real.system();

    const echo = try s.shell(a, "echo hi; exit 3", .{});
    try testing.expectEqual(@as(?u8, 3), echo.code);
    try testing.expectEqualStrings("hi\n", echo.stdout);
    const env = try s.shell(a, "echo $ZPROV_TEST", .{ .env = &.{.{ .name = "ZPROV_TEST", .value = "x" }} });
    try testing.expectEqualStrings("x\n", env.stdout);
    const missing = try s.run(a, &.{"/nonexistent/zprov-test-program"}, .{});
    try testing.expectEqual(@as(?u8, 127), missing.code);

    try testing.expect(try s.readFile(a, "/nonexistent/zprov") == null);
    try testing.expect(try s.info("/nonexistent/zprov") == null);
    try testing.expectEqual(Kind.directory, (try s.info("/")).?.kind);
    try testing.expect((try s.owner(a, "/")) != null);
}
