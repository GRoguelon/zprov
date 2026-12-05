//! Everything zprov does to observe (and later change) the machine goes
//! through `System`, so checks can be tested against `FakeSystem`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Shell = @import("shell.zig").Shell;
const shell_mod = @import("shell.zig");

pub const Kind = enum { file, directory, symlink, other };

pub const Info = struct {
    kind: Kind,
    /// Permission bits (including setuid/setgid/sticky). Windows has none:
    /// zprov reports 0o644 for files and 0o755 for directories there.
    mode: u12,
};

/// Whether the machine has POSIX modes and owners (not Windows).
pub const has_modes = builtin.os.tag != .windows;

pub const Owner = struct {
    user: []const u8,
    group: []const u8,
};

pub const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

/// Hooks called while a command runs, to show progress: `tick` about every
/// `Watch.interval`, and `output` with everything the command printed so
/// far whenever it prints more.
pub const Watch = struct {
    ctx: *anyopaque,
    tickFn: *const fn (ctx: *anyopaque) void,
    outputFn: *const fn (ctx: *anyopaque, stdout: []const u8, stderr: []const u8) void,

    pub const interval_ms = 80;
};

pub const RunOptions = struct {
    cwd: ?[]const u8 = null,
    /// Added to (or overriding) the process environment.
    env: []const EnvVar = &.{},
    /// Written to the program's standard input (meant for small inputs such
    /// as a secret; the program should read it before producing output).
    stdin: ?[]const u8 = null,
    /// Attach stdin and stderr to the terminal so the program can prompt
    /// the user; stdout is still captured (e.g. `op signin --raw`).
    interactive: bool = false,
    /// Report progress while the command runs (ignored when interactive).
    watch: ?Watch = null,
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

/// A shell command ready to run (see `System.prepareShell`).
pub const ShellRun = struct {
    /// The command line given to the shell.
    command: []const u8,
    argv: []const []const u8,
    /// The script written for the command, removed by `finishShell`.
    script: ?[]const u8 = null,
};

pub const Error = error{
    /// An unexpected failure; `System.last_error` describes it.
    SystemError,
    /// Not allowed for this user (a retry through sudo may work).
    AccessDenied,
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
        runAttached: *const fn (*anyopaque, Allocator, []const []const u8) Error!?u8,
        writeFile: *const fn (*anyopaque, Allocator, []const u8, []const u8, ?u12) Error!void,
        makeDir: *const fn (*anyopaque, []const u8, ?u12) Error!void,
        setMode: *const fn (*anyopaque, []const u8, u12) Error!void,
        symlink: *const fn (*anyopaque, Allocator, []const u8, []const u8) Error!void,
        delete: *const fn (*anyopaque, []const u8, bool) Error!void,
        scratchPath: *const fn (*anyopaque, Allocator, []const u8) Error![]const u8,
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

    /// Run a command line with `sh`.
    pub fn shell(s: System, arena: Allocator, sh: Shell, command: []const u8, options: RunOptions) Error!RunResult {
        const prepared = try s.prepareShell(arena, sh, command);
        defer s.finishShell(prepared);
        return s.run(arena, prepared.argv, options);
    }

    /// The argv that runs `command` with `sh`; for cmd.exe, this writes
    /// the script it runs. Call `finishShell` once it has run.
    pub fn prepareShell(s: System, arena: Allocator, sh: Shell, command: []const u8) Error!ShellRun {
        if (!sh.needsScript()) return .{ .command = command, .argv = try shell_mod.argv(arena, sh, command, null) };
        const path = try s.vtable.scratchPath(s.ptr, arena, ".cmd");
        try s.writeFile(arena, path, try shell_mod.script(arena, command), null);
        return .{ .command = command, .argv = try shell_mod.argv(arena, sh, command, path), .script = path };
    }

    /// Remove the script `prepareShell` wrote, if any.
    pub fn finishShell(s: System, prepared: ShellRun) void {
        if (prepared.script) |path| s.delete(path, false) catch {};
    }

    /// Run a program attached to the terminal (it can prompt the user);
    /// returns its exit code, null if killed by a signal.
    pub fn runAttached(s: System, arena: Allocator, argv: []const []const u8) Error!?u8 {
        return s.vtable.runAttached(s.ptr, arena, argv);
    }

    /// Replace `path` atomically with `data`. `mode` defaults to the
    /// existing file's mode (or the umask default for a new file).
    pub fn writeFile(s: System, arena: Allocator, path: []const u8, data: []const u8, mode: ?u12) Error!void {
        return s.vtable.writeFile(s.ptr, arena, path, data, mode);
    }

    /// Create a directory and its parents (`mkdir -p`); `mode` applies to
    /// the last one.
    pub fn makeDir(s: System, path: []const u8, mode: ?u12) Error!void {
        return s.vtable.makeDir(s.ptr, path, mode);
    }

    pub fn setMode(s: System, path: []const u8, mode: u12) Error!void {
        return s.vtable.setMode(s.ptr, path, mode);
    }

    /// Make `path` a symlink to `target`, replacing a file or link there.
    pub fn symlink(s: System, arena: Allocator, target: []const u8, path: []const u8) Error!void {
        return s.vtable.symlink(s.ptr, arena, target, path);
    }

    /// Delete a file, link or (empty, unless `recursive`) directory.
    pub fn delete(s: System, path: []const u8, recursive: bool) Error!void {
        return s.vtable.delete(s.ptr, path, recursive);
    }

    pub fn lastError(s: System) []const u8 {
        return s.vtable.lastError(s.ptr);
    }
};

/// Replace a leading `~` or `~/` with `home`.
pub fn expandHome(arena: Allocator, path: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, path, "~")) return home;
    if (std.mem.startsWith(u8, path, "~/")) return joinPath(arena, home, path[2..]);
    return path;
}

/// Whether two paths are the same, `/` and `\\` being the same separator on
/// Windows (which stores a link target with `\\`).
pub fn samePath(windows: bool, a: []const u8, b: []const u8) bool {
    if (!windows) return std.mem.eql(u8, a, b);
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const xs = x == '/' or x == '\\';
        const ys = y == '/' or y == '\\';
        if (xs != ys or (!xs and x != y)) return false;
    }
    return true;
}

/// `dir/rest`, with `/` on every platform (Windows accepts it), so paths
/// keep the separator the configuration uses.
pub fn joinPath(arena: Allocator, dir: []const u8, rest: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return rest;
    const sep = dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\';
    return std.mem.concat(arena, u8, &.{ dir, if (sep) "" else "/", rest });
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
            .runAttached = runAttached,
            .writeFile = writeFile,
            .makeDir = makeDir,
            .setMode = setMode,
            .symlink = symlink,
            .delete = delete,
            .scratchPath = scratchPath,
            .lastError = lastError,
        } };
    }

    /// Permission problems become `AccessDenied`; anything else a
    /// described `SystemError`.
    fn failOp(r: *RealSystem, err: anyerror, op: []const u8, path: []const u8) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        _ = r.fail("cannot {s} '{s}': {t}", .{ op, path, err }) catch {};
        return switch (err) {
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
            else => error.SystemError,
        };
    }

    /// A unique temporary name next to `path`, for atomic replacement.
    fn tempPath(r: *RealSystem, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        var bytes: [8]u8 = undefined;
        r.io.random(&bytes);
        const dir = std.fs.path.dirname(path) orelse ".";
        return std.fmt.allocPrint(arena, "{s}/.{s}.zprov-{x}", .{ dir, std.fs.path.basename(path), std.mem.readInt(u64, &bytes, .little) });
    }

    /// A new path in the temporary directory, ending in `ext`.
    fn scratchPath(ptr: *anyopaque, arena: Allocator, ext: []const u8) Error![]const u8 {
        const r = self(ptr);
        const dir = for ([_][]const u8{ "TEMP", "TMP", "TMPDIR" }) |name| {
            if (r.environ.get(name)) |v| if (v.len > 0) break v;
        } else if (builtin.os.tag == .windows) "." else "/tmp";
        var bytes: [8]u8 = undefined;
        r.io.random(&bytes);
        const name = try std.fmt.allocPrint(arena, "zprov-{x}{s}", .{ std.mem.readInt(u64, &bytes, .little), ext });
        return std.fs.path.join(arena, &.{ dir, name });
    }

    fn writeFile(ptr: *anyopaque, arena: Allocator, path: []const u8, data: []const u8, mode: ?u12) Error!void {
        const r = self(ptr);
        const keep_mode = mode orelse if (try info(ptr, path)) |i| (if (i.kind == .file) i.mode else null) else null;
        const tmp = try r.tempPath(arena, path);
        const cwd = Io.Dir.cwd();
        cwd.writeFile(r.io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true } }) catch |err|
            return r.failOp(err, "write", path);
        errdefer cwd.deleteFile(r.io, tmp) catch {};
        if (has_modes) if (keep_mode) |m| cwd.setFilePermissions(r.io, tmp, .fromMode(m), .{}) catch |err|
            return r.failOp(err, "set the mode of", path);
        cwd.rename(tmp, cwd, path, r.io) catch |err| return r.failOp(err, "replace", path);
    }

    fn makeDir(ptr: *anyopaque, path: []const u8, mode: ?u12) Error!void {
        const r = self(ptr);
        Io.Dir.cwd().createDirPath(r.io, path) catch |err| return r.failOp(err, "create directory", path);
        if (mode) |m| try setMode(ptr, path, m);
    }

    fn setMode(ptr: *anyopaque, path: []const u8, mode: u12) Error!void {
        if (!has_modes) return;
        const r = self(ptr);
        Io.Dir.cwd().setFilePermissions(r.io, path, .fromMode(mode), .{}) catch |err|
            return r.failOp(err, "set the mode of", path);
    }

    fn symlink(ptr: *anyopaque, arena: Allocator, target: []const u8, path: []const u8) Error!void {
        const r = self(ptr);
        const tmp = try r.tempPath(arena, path);
        const cwd = Io.Dir.cwd();
        cwd.symLink(r.io, target, tmp, .{}) catch |err| return r.failOp(err, "create link", path);
        errdefer cwd.deleteFile(r.io, tmp) catch {};
        cwd.rename(tmp, cwd, path, r.io) catch |err| return r.failOp(err, "replace", path);
    }

    fn delete(ptr: *anyopaque, path: []const u8, recursive: bool) Error!void {
        const r = self(ptr);
        const i = (try info(ptr, path)) orelse return;
        const cwd = Io.Dir.cwd();
        const result = if (i.kind != .directory)
            cwd.deleteFile(r.io, path)
        else if (recursive)
            cwd.deleteTree(r.io, path)
        else
            cwd.deleteDir(r.io, path);
        result catch |err| return r.failOp(err, "delete", path);
    }

    fn runAttached(ptr: *anyopaque, _: Allocator, argv: []const []const u8) Error!?u8 {
        const r = self(ptr);
        var child = std.process.spawn(r.io, .{ .argv = argv }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return 127,
            else => return r.fail("cannot run '{s}': {t}", .{ argv[0], err }),
        };
        const term = child.wait(r.io) catch |err| return r.fail("waiting for '{s}' failed: {t}", .{ argv[0], err });
        return switch (term) {
            .exited => |code| code,
            else => null,
        };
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
            .mode = if (has_modes) @truncate(st.permissions.toMode() & 0o7777) else if (st.kind == .directory) 0o755 else 0o644,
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
        if (options.stdin != null or options.interactive or options.watch != null)
            return r.runWithInput(arena, argv, options, if (env_map) |*m| m else null);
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

    /// `run` with data on stdin, attached to the terminal, or watched.
    fn runWithInput(r: *RealSystem, arena: Allocator, argv: []const []const u8, options: RunOptions, env_map: ?*const std.process.Environ.Map) Error!RunResult {
        const limit: Io.Limit = .limited(16 * 1024 * 1024);
        var child = std.process.spawn(r.io, .{
            .argv = argv,
            .cwd = if (options.cwd) |c| .{ .path = c } else .inherit,
            .environ_map = env_map,
            .stdin = if (options.stdin != null) .pipe else if (options.interactive) .inherit else .ignore,
            .stdout = .pipe,
            .stderr = if (options.interactive) .inherit else .pipe,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return .{ .code = 127, .stdout = "", .stderr = try std.fmt.allocPrint(arena, "command not found: {s}", .{argv[0]}) },
            else => return r.fail("cannot run '{s}': {t}", .{ argv[0], err }),
        };
        defer child.kill(r.io);
        if (options.stdin) |data| {
            // The program may exit without reading everything; that is its
            // business, not an error here.
            child.stdin.?.writeStreamingAll(r.io, data) catch {};
            child.stdin.?.close(r.io);
            child.stdin = null;
        }

        var stdout: []const u8 = "";
        var stderr: []const u8 = "";
        if (options.interactive) {
            var buf: [4096]u8 = undefined;
            var reader = child.stdout.?.reader(r.io, &buf);
            stdout = reader.interface.allocRemaining(arena, limit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return r.fail("reading the output of '{s}' failed: {t}", .{ argv[0], err }),
            };
        } else {
            var buffers: Io.File.MultiReader.Buffer(2) = undefined;
            var multi: Io.File.MultiReader = undefined;
            multi.init(arena, r.io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
            defer multi.deinit();
            const watch = options.watch;
            const timeout: Io.Timeout = if (watch != null)
                .{ .duration = .{ .raw = .fromMilliseconds(Watch.interval_ms), .clock = .awake } }
            else
                .none;
            while (true) {
                if (multi.fill(64, timeout)) |_| {
                    if (watch) |wt| wt.outputFn(wt.ctx, multi.reader(0).buffered(), multi.reader(1).buffered());
                } else |err| switch (err) {
                    error.EndOfStream => break,
                    error.Timeout => if (watch) |wt| wt.tickFn(wt.ctx),
                    else => return r.fail("reading the output of '{s}' failed: {t}", .{ argv[0], err }),
                }
            }
            multi.checkAnyError() catch |err| return r.fail("reading the output of '{s}' failed: {t}", .{ argv[0], err });
            stdout = try multi.toOwnedSlice(0);
            stderr = try multi.toOwnedSlice(1);
        }
        const term = child.wait(r.io) catch |err| return r.fail("waiting for '{s}' failed: {t}", .{ argv[0], err });
        return .{
            .code = switch (term) {
                .exited => |code| code,
                else => null,
            },
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        return self(ptr).last_error;
    }
};

// ---------------------------------------------------------------------------
// A machine in memory, for tests

pub const FakeSystem = struct {
    files: std.ArrayList(File) = .empty,
    commands: []const Command = &.{},
    /// Paths under these prefixes cannot be written (to exercise sudo).
    protected: []const []const u8 = &.{},
    /// Every command run, as argv joined by spaces.
    ran: std.ArrayList([]const u8) = .empty,
    /// The stdin given to each command in `ran` (null when none).
    inputs: std.ArrayList(?[]const u8) = .empty,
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
        stderr: []const u8 = "",
    };

    pub fn init(arena: Allocator, files: []const File, commands: []const Command) Allocator.Error!FakeSystem {
        var f: FakeSystem = .{ .arena = arena, .commands = commands };
        try f.files.appendSlice(arena, files);
        return f;
    }

    pub fn system(f: *FakeSystem) System {
        return .{ .ptr = f, .vtable = &.{
            .readFile = readFile,
            .info = info,
            .readLink = readLink,
            .owner = owner,
            .run = run,
            .runAttached = runAttached,
            .writeFile = writeFile,
            .makeDir = makeDir,
            .setMode = setMode,
            .symlink = symlink,
            .delete = delete,
            .scratchPath = scratchPath,
            .lastError = lastError,
        } };
    }

    fn self(ptr: *anyopaque) *FakeSystem {
        return @ptrCast(@alignCast(ptr));
    }

    pub fn find(f: *FakeSystem, path: []const u8) ?*File {
        for (f.files.items) |*file| if (std.mem.eql(u8, file.path, path)) return file;
        return null;
    }

    fn checkWritable(f: *FakeSystem, path: []const u8) Error!void {
        for (f.protected) |prefix| if (std.mem.startsWith(u8, path, prefix)) return error.AccessDenied;
    }

    fn put(f: *FakeSystem, file: File) Allocator.Error!void {
        if (f.find(file.path)) |existing| existing.* = file else try f.files.append(f.arena, file);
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

    fn run(ptr: *anyopaque, _: Allocator, argv: []const []const u8, options: RunOptions) Error!RunResult {
        const f = self(ptr);
        const joined = try std.mem.join(f.arena, " ", argv);
        try f.ran.append(f.arena, joined);
        try f.inputs.append(f.arena, options.stdin);
        for (f.commands) |c| {
            if (std.mem.eql(u8, c.argv, joined)) return .{ .code = c.code, .stdout = c.stdout, .stderr = c.stderr };
        }
        return .{ .code = 127, .stdout = "", .stderr = "command not found" };
    }

    fn runAttached(ptr: *anyopaque, arena: Allocator, argv: []const []const u8) Error!?u8 {
        return (try run(ptr, arena, argv, .{})).code;
    }

    /// `/tmp/zprov-<n><ext>`, numbered by the commands run so far.
    fn scratchPath(ptr: *anyopaque, _: Allocator, ext: []const u8) Error![]const u8 {
        const f = self(ptr);
        return std.fmt.allocPrint(f.arena, "/tmp/zprov-{d}{s}", .{ f.ran.items.len + 1, ext });
    }

    fn writeFile(ptr: *anyopaque, _: Allocator, path: []const u8, data: []const u8, mode: ?u12) Error!void {
        const f = self(ptr);
        try f.checkWritable(path);
        const old = f.find(path);
        try f.put(.{
            .path = path,
            .content = try f.arena.dupe(u8, data),
            .mode = mode orelse if (old) |o| o.mode else 0o644,
            .user = if (old) |o| o.user else "me",
            .group = if (old) |o| o.group else "staff",
        });
    }

    fn makeDir(ptr: *anyopaque, path: []const u8, mode: ?u12) Error!void {
        const f = self(ptr);
        try f.checkWritable(path);
        if (f.find(path)) |existing| {
            if (mode) |m| existing.mode = m;
            return;
        }
        try f.put(.{ .path = path, .kind = .directory, .mode = mode orelse 0o755 });
    }

    fn setMode(ptr: *anyopaque, path: []const u8, mode: u12) Error!void {
        const f = self(ptr);
        try f.checkWritable(path);
        const file = f.find(path) orelse return error.SystemError;
        file.mode = mode;
    }

    fn symlink(ptr: *anyopaque, _: Allocator, target: []const u8, path: []const u8) Error!void {
        const f = self(ptr);
        try f.checkWritable(path);
        try f.put(.{ .path = path, .kind = .symlink, .target = target, .mode = 0o755 });
    }

    fn delete(ptr: *anyopaque, path: []const u8, recursive: bool) Error!void {
        const f = self(ptr);
        try f.checkWritable(path);
        var i: usize = 0;
        while (i < f.files.items.len) {
            const p = f.files.items[i].path;
            const inside = recursive and std.mem.startsWith(u8, p, path) and p.len > path.len and p[path.len] == '/';
            if (std.mem.eql(u8, p, path) or inside) _ = f.files.orderedRemove(i) else i += 1;
        }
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
    var fake: FakeSystem = try .init(arena.allocator(), &.{
        .{ .path = "/a", .content = "hello" },
        .{ .path = "/l", .kind = .symlink, .target = "/a" },
    }, &.{.{ .argv = "brew list git", .stdout = "git" }});
    const s = fake.system();
    try testing.expectEqualStrings("hello", (try s.readFile(arena.allocator(), "/a")).?);
    try testing.expect(try s.readFile(arena.allocator(), "/missing") == null);
    try testing.expectEqual(Kind.symlink, (try s.info("/l")).?.kind);
    try testing.expectEqualStrings("/a", (try s.readLink(arena.allocator(), "/l")).?);
    try testing.expect((try s.run(arena.allocator(), &.{ "brew", "list", "git" }, .{})).ok());
    try testing.expectEqual(@as(?u8, 127), (try s.run(arena.allocator(), &.{"nope"}, .{})).code);
    try testing.expectEqual(@as(usize, 2), fake.ran.items.len);
}

test "paths join with /" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("C:\\Users\\me/.gitconfig", try expandHome(a, "~/.gitconfig", "C:\\Users\\me"));
    try testing.expectEqualStrings("/home/me/x", try expandHome(a, "~/x", "/home/me"));
    try testing.expectEqualStrings("/x", try joinPath(a, "/", "x"));
    try testing.expectEqualStrings("x", try joinPath(a, "", "x"));
    try testing.expectEqualStrings("~x", try expandHome(a, "~x", "/home/me"));

    try testing.expect(samePath(true, "C:\\Users\\me/x/y", "C:\\Users\\me\\x\\y"));
    try testing.expect(!samePath(false, "/a/b", "/a\\b"));
    try testing.expect(!samePath(true, "C:/a/b", "C:/a/c"));
    try testing.expect(!samePath(true, "C:/a", "C:/a/"));
}

test "real system on this machine" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    var real: RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    const s = real.system();

    const echo = try s.shell(a, .sh, "echo hi; exit 3", .{});
    try testing.expectEqual(@as(?u8, 3), echo.code);
    try testing.expectEqualStrings("hi\n", echo.stdout);
    const env = try s.shell(a, .sh, "echo $ZPROV_TEST", .{ .env = &.{.{ .name = "ZPROV_TEST", .value = "x" }} });
    try testing.expectEqualStrings("x\n", env.stdout);
    const missing = try s.run(a, &.{"/nonexistent/zprov-test-program"}, .{});
    try testing.expectEqual(@as(?u8, 127), missing.code);
    const fed = try s.run(a, &.{"cat"}, .{ .stdin = "secret\n" });
    try testing.expectEqualStrings("secret\n", fed.stdout);
    const fed_env = try s.shell(a, .sh, "read v; echo \"$v-$X\"; echo err >&2", .{ .stdin = "in\n", .env = &.{.{ .name = "X", .value = "x" }} });
    try testing.expectEqualStrings("in-x\n", fed_env.stdout);
    try testing.expectEqualStrings("err\n", fed_env.stderr);
    const attached = try s.shell(a, .sh, "echo captured", .{ .interactive = true });
    try testing.expectEqualStrings("captured\n", attached.stdout);
    try testing.expectEqual(@as(?u8, 127), (try s.run(a, &.{"/nonexistent/x"}, .{ .stdin = "" })).code);

    try testing.expect(try s.readFile(a, "/nonexistent/zprov") == null);
    try testing.expect(try s.info("/nonexistent/zprov") == null);
    try testing.expectEqual(Kind.directory, (try s.info("/")).?.kind);
    try testing.expect((try s.owner(a, "/")) != null);
}

test "real system reports progress while a command runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    var real: RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    const Seen = struct {
        ticks: usize = 0,
        outputs: usize = 0,
        last_stdout: []const u8 = "",
        fn tick(ctx: *anyopaque) void {
            const self_: *@This() = @ptrCast(@alignCast(ctx));
            self_.ticks += 1;
        }
        fn output(ctx: *anyopaque, out: []const u8, err: []const u8) void {
            _ = err;
            const self_: *@This() = @ptrCast(@alignCast(ctx));
            self_.outputs += 1;
            self_.last_stdout = out;
        }
    };
    var seen: Seen = .{};
    const res = try real.system().shell(a, .sh, "echo one; sleep 0.3; echo two; echo warn >&2", .{
        .watch = .{ .ctx = &seen, .tickFn = Seen.tick, .outputFn = Seen.output },
    });
    try testing.expect(res.ok());
    try testing.expectEqualStrings("one\ntwo\n", res.stdout);
    try testing.expectEqualStrings("warn\n", res.stderr);
    // The 0.3 s pause spans a few 80 ms ticks.
    try testing.expect(seen.ticks >= 2);
    try testing.expect(seen.outputs >= 2);
}

test "real system writes, links and deletes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var environ: std.process.Environ.Map = .init(a);
    var real: RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    const s = real.system();
    const p = struct {
        fn join(al: Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(al, &.{ dir, name });
        }
    }.join;

    // Windows has no modes: zprov reports fixed ones.
    const mode = struct {
        fn of(want: u12, kind: Kind) u12 {
            return if (has_modes) want else if (kind == .directory) 0o755 else 0o644;
        }
    }.of;

    const dir = try p(a, base, "x/y");
    try s.makeDir(dir, 0o750);
    try testing.expectEqual(Info{ .kind = .directory, .mode = mode(0o750, .directory) }, (try s.info(dir)).?);

    const file = try p(a, dir, "f");
    try s.writeFile(a, file, "one\n", 0o600);
    try testing.expectEqualStrings("one\n", (try s.readFile(a, file)).?);
    try testing.expectEqual(mode(0o600, .file), (try s.info(file)).?.mode);
    // Rewriting keeps the mode.
    try s.writeFile(a, file, "two\n", null);
    try testing.expectEqualStrings("two\n", (try s.readFile(a, file)).?);
    try testing.expectEqual(mode(0o600, .file), (try s.info(file)).?.mode);
    try s.setMode(file, 0o640);
    try testing.expectEqual(mode(0o640, .file), (try s.info(file)).?.mode);

    const link = try p(a, base, "link");
    try s.symlink(a, file, link);
    try testing.expect(samePath(!has_modes, file, (try s.readLink(a, link)).?));
    try s.symlink(a, dir, link);
    try testing.expect(samePath(!has_modes, dir, (try s.readLink(a, link)).?));

    try s.delete(link, false);
    try testing.expect(try s.info(link) == null);
    try testing.expectError(error.SystemError, s.delete(try p(a, base, "x"), false));
    try s.delete(try p(a, base, "x"), true);
    try testing.expect(try s.info(dir) == null);
    try s.delete(try p(a, base, "never-existed"), false);
}

test "real shells on Windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ = try std.process.Environ.createMap(testing.environ, a);
    var real: RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    const s = real.system();

    const ps = try s.shell(a, .powershell, "Write-Output \"hi 'there'\"; exit 3", .{});
    try testing.expectEqual(@as(?u8, 3), ps.code);
    try testing.expectEqualStrings("hi 'there'", std.mem.trim(u8, ps.stdout, "\r\n"));
    // A failing cmdlet fails the command.
    try testing.expectEqual(@as(?u8, 1), (try s.shell(a, .powershell, "Get-Item C:/nonexistent/zprov; Write-Output after", .{})).code);
    const fed = try s.shell(a, .powershell, "$input | ForEach-Object { \"got $_\" }", .{ .stdin = "x\n" });
    try testing.expectEqualStrings("got x", std.mem.trim(u8, fed.stdout, "\r\n"));

    const cmd = try s.shell(a, .cmd, "echo \"a & b\"%ZPROV_TEST%&& exit /b 4", .{ .env = &.{.{ .name = "ZPROV_TEST", .value = "!" }} });
    try testing.expectEqual(@as(?u8, 4), cmd.code);
    try testing.expectEqualStrings("\"a & b\"!", std.mem.trim(u8, cmd.stdout, " \r\n"));
}
