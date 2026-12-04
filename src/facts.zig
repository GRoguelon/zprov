//! Facts about the machine (docs/SPEC.md §3), detected once at startup and
//! used by templates, `when:` expressions and platform matching.
//!
//! `detect` does all its I/O through a probe so it can be tested against
//! fake machines; `SystemProbe` is the real one.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");

pub const Facts = struct {
    /// macos, linux or windows (WSL reports linux with `wsl = true`).
    os: platform.Os,
    os_version: []const u8 = "",
    distro: []const u8 = "",
    distro_version: []const u8 = "",
    distro_like: []const []const u8 = &.{},
    arch: []const u8,
    wsl: bool = false,
    /// Main package manager, used when an action does not say otherwise.
    pkg: ?[]const u8 = null,
    /// Every package manager found (`cask` comes with `brew`).
    pkg_managers: []const []const u8 = &.{},
    service: ?[]const u8 = null,
    /// Shell for string commands: `sh`, or on Windows `pwsh` (PowerShell 7)
    /// when installed, else `powershell` (Windows PowerShell 5.1).
    shell: []const u8 = "sh",
    hostname: []const u8 = "",
    user: []const u8 = "",
    home: []const u8 = "",
};

/// A package manager and the program that proves it is installed.
const Manager = struct { name: []const u8, program: []const u8 };

const linux_managers = [_]Manager{
    .{ .name = "apt", .program = "apt-get" },
    .{ .name = "dnf", .program = "dnf" },
    .{ .name = "pacman", .program = "pacman" },
};

const windows_managers = [_]Manager{
    .{ .name = "winget", .program = "winget" },
    .{ .name = "choco", .program = "choco" },
};

/// Preferred package manager per distro family.
const families = [_]struct { manager: []const u8, distros: []const []const u8 }{
    .{ .manager = "apt", .distros = &.{ "debian", "ubuntu", "linuxmint", "pop" } },
    .{ .manager = "dnf", .distros = &.{ "fedora", "rhel", "centos", "rocky", "almalinux" } },
    .{ .manager = "pacman", .distros = &.{ "arch", "manjaro", "endeavouros" } },
};

fn preferredManager(distro: []const u8, like: []const []const u8) ?[]const u8 {
    for (families) |family| {
        for (family.distros) |d| {
            if (std.mem.eql(u8, d, distro)) return family.manager;
            for (like) |l| if (std.mem.eql(u8, d, l)) return family.manager;
        }
    }
    return null;
}

pub fn archName(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "arm64",
        else => @tagName(arch),
    };
}

/// Detect the facts of the machine described by `os`/`arch`, using
/// `probe` for every observation. `probe` provides:
///   readFile(arena, path) ?[]const u8, exists(path) bool,
///   findProgram(arena, name) bool, env(name) ?[]const u8,
///   hostname(arena) []const u8, kernelRelease(arena) []const u8
pub fn detect(arena: Allocator, os: platform.Os, arch: std.Target.Cpu.Arch, probe: anytype) Allocator.Error!Facts {
    std.debug.assert(os != .wsl);
    var f: Facts = .{ .os = os, .arch = archName(arch) };
    f.user = probe.env("USER") orelse probe.env("LOGNAME") orelse probe.env("USERNAME") orelse "";
    f.home = probe.env("HOME") orelse probe.env("USERPROFILE") orelse "";
    f.hostname = probe.hostname(arena);

    var managers: std.ArrayList([]const u8) = .empty;
    switch (os) {
        .macos => {
            if (probe.readFile(arena, "/System/Library/CoreServices/SystemVersion.plist")) |xml|
                f.os_version = plistProductVersion(xml) orelse "";
            f.service = "launchd";
            if (probe.findProgram(arena, "brew")) {
                try managers.appendSlice(arena, &.{ "brew", "cask" });
                f.pkg = "brew";
            }
        },
        .linux => {
            f.os_version = probe.kernelRelease(arena);
            f.wsl = probe.env("WSL_DISTRO_NAME") != null or isWslKernel(f.os_version);
            if (probe.readFile(arena, "/etc/os-release") orelse probe.readFile(arena, "/usr/lib/os-release")) |text| {
                const r = try parseOsRelease(arena, text);
                f.distro = r.id;
                f.distro_version = r.version_id;
                f.distro_like = r.id_like;
            }
            if (probe.exists("/run/systemd/system")) f.service = "systemd";
            for (linux_managers) |m| {
                if (probe.findProgram(arena, m.program)) try managers.append(arena, m.name);
            }
            const preferred = preferredManager(f.distro, f.distro_like);
            f.pkg = for (managers.items) |m| {
                if (preferred != null and std.mem.eql(u8, m, preferred.?)) break m;
            } else if (managers.items.len > 0) managers.items[0] else null;
        },
        .windows => {
            for (windows_managers) |m| {
                if (probe.findProgram(arena, m.program)) try managers.append(arena, m.name);
            }
            if (managers.items.len > 0) f.pkg = managers.items[0];
            f.shell = if (probe.findProgram(arena, "pwsh")) "pwsh" else "powershell";
            f.service = "scm";
        },
        .wsl => unreachable,
    }
    f.pkg_managers = managers.items;
    return f;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// Whether `s` selects the machine described by `f`.
pub fn matches(f: Facts, s: platform.Selector) bool {
    const os = s.os orelse return true;
    if (os == .wsl) {
        if (!f.wsl) return false;
    } else if (os != f.os) return false;
    const q = s.qualifier orelse return true;
    return switch (q.kind) {
        .package_manager => contains(f.pkg_managers, q.name),
        .service_manager => if (f.service) |svc| std.mem.eql(u8, svc, q.name) else false,
        .distro => std.mem.eql(u8, f.distro, q.name) or contains(f.distro_like, q.name),
    };
}

/// Whether any selector of an action's `platforms:` list selects `f`
/// (an empty list selects every machine).
pub fn matchesAny(f: Facts, selectors: []const platform.Selector) bool {
    if (selectors.len == 0) return true;
    for (selectors) |s| if (matches(f, s)) return true;
    return false;
}

/// Index of the best override for `f`: the most specific matching choice,
/// the first written on a tie. `choices` items need a `selector` field.
pub fn choose(choices: anytype, f: Facts) ?usize {
    var best: ?usize = null;
    var best_rank: u8 = 0;
    for (choices, 0..) |c, i| {
        if (!matches(f, c.selector)) continue;
        const rank = c.selector.specificity();
        if (best == null or rank > best_rank) {
            best = i;
            best_rank = rank;
        }
    }
    return best;
}

/// Facts for `--platform`: the selected platform with typical defaults,
/// keeping the user's identity. Selecting the current OS without a
/// qualifier returns `base` unchanged.
pub fn simulate(arena: Allocator, base: Facts, s: platform.Selector) Allocator.Error!Facts {
    const target_os: platform.Os = switch (s.os orelse return base) {
        .wsl => .linux,
        else => |os| os,
    };
    const wsl = s.os == .wsl;
    var f = base;
    if (target_os != base.os or wsl != base.wsl) {
        f = .{ .os = target_os, .wsl = wsl, .arch = base.arch, .hostname = base.hostname, .user = base.user, .home = base.home };
        switch (target_os) {
            .macos => {
                f.pkg = "brew";
                f.pkg_managers = &.{ "brew", "cask" };
                f.service = "launchd";
            },
            .linux => f.service = "systemd",
            .windows => {
                f.shell = "powershell";
                f.service = "scm";
            },
            .wsl => {},
        }
    }
    const q = s.qualifier orelse return f;
    switch (q.kind) {
        .package_manager => {
            const is_brew = std.mem.eql(u8, q.name, "brew") or std.mem.eql(u8, q.name, "cask");
            f.pkg = if (is_brew) "brew" else q.name;
            f.pkg_managers = if (is_brew) &.{ "brew", "cask" } else try arena.dupe([]const u8, &.{q.name});
        },
        .service_manager => f.service = q.name,
        .distro => {
            f.distro = q.name;
            f.distro_version = "";
            f.distro_like = &.{};
            if (preferredManager(q.name, &.{})) |m| {
                f.pkg = m;
                f.pkg_managers = try arena.dupe([]const u8, &.{m});
            }
        },
    }
    return f;
}

/// Detect the facts of the machine zprov runs on.
pub fn detectSystem(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) Allocator.Error!Facts {
    const os: platform.Os = switch (builtin.os.tag) {
        .macos => .macos,
        .windows => .windows,
        else => .linux,
    };
    const probe: SystemProbe = .{ .io = io, .environ = environ };
    return detect(arena, os, builtin.cpu.arch, probe);
}

pub const SystemProbe = struct {
    io: Io,
    environ: *const std.process.Environ.Map,

    pub fn readFile(p: SystemProbe, arena: Allocator, path: []const u8) ?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(p.io, path, arena, .limited(64 * 1024)) catch null;
    }

    pub fn exists(p: SystemProbe, path: []const u8) bool {
        Io.Dir.cwd().access(p.io, path, .{}) catch return false;
        return true;
    }

    /// Whether `name` is an executable in one of the `PATH` directories
    /// (`name.exe` on Windows).
    pub fn findProgram(p: SystemProbe, arena: Allocator, name: []const u8) bool {
        const path = p.env("PATH") orelse return false;
        const file = if (builtin.os.tag == .windows) std.mem.concat(arena, u8, &.{ name, ".exe" }) catch return false else name;
        var dirs = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
        while (dirs.next()) |dir| {
            const full = std.fs.path.join(arena, &.{ dir, file }) catch return false;
            Io.Dir.cwd().access(p.io, full, .{ .execute = true }) catch continue;
            return true;
        }
        return false;
    }

    pub fn env(p: SystemProbe, name: []const u8) ?[]const u8 {
        const value = p.environ.get(name) orelse return null;
        return if (value.len == 0) null else value;
    }

    pub fn hostname(p: SystemProbe, arena: Allocator) []const u8 {
        if (builtin.os.tag == .windows) return p.env("COMPUTERNAME") orelse "";
        var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        const name = std.posix.gethostname(&buf) catch return "";
        return arena.dupe(u8, name) catch "";
    }

    pub fn kernelRelease(_: SystemProbe, arena: Allocator) []const u8 {
        if (builtin.os.tag == .windows) return "";
        const uts = std.posix.uname();
        return arena.dupe(u8, std.mem.sliceTo(&uts.release, 0)) catch "";
    }
};

/// The fields of `/etc/os-release` that zprov uses.
pub const OsRelease = struct {
    id: []const u8 = "",
    version_id: []const u8 = "",
    /// Distros this one derives from (`ID_LIKE`), e.g. `debian` for Ubuntu.
    id_like: []const []const u8 = &.{},
};

/// Parse an os-release file (freedesktop.org format: `KEY=value` lines,
/// values optionally quoted). Unknown keys and malformed lines are ignored.
pub fn parseOsRelease(arena: Allocator, text: []const u8) Allocator.Error!OsRelease {
    var out: OsRelease = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = try unquote(arena, line[eq + 1 ..]);
        if (std.mem.eql(u8, key, "ID")) {
            out.id = value;
        } else if (std.mem.eql(u8, key, "VERSION_ID")) {
            out.version_id = value;
        } else if (std.mem.eql(u8, key, "ID_LIKE")) {
            var list: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeAny(u8, value, " \t");
            while (words.next()) |w| try list.append(arena, w);
            out.id_like = list.items;
        }
    }
    return out;
}

/// Shell-style quoting as used by os-release: "double" (with backslash
/// escapes) or 'single'. Unbalanced quotes are kept as they are.
fn unquote(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (value.len < 2) return value;
    const q = value[0];
    if ((q != '"' and q != '\'') or value[value.len - 1] != q) return value;
    const inner = value[1 .. value.len - 1];
    if (q == '\'' or std.mem.findScalar(u8, inner, '\\') == null) return inner;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) i += 1;
        try out.append(arena, inner[i]);
    }
    return out.items;
}

/// `ProductVersion` from macOS's SystemVersion.plist (XML), or null.
pub fn plistProductVersion(xml: []const u8) ?[]const u8 {
    const key = "<key>ProductVersion</key>";
    const after_key = (std.mem.find(u8, xml, key) orelse return null) + key.len;
    const open = "<string>";
    const start = (std.mem.findPos(u8, xml, after_key, open) orelse return null) + open.len;
    // The value must directly follow the key (only whitespace in between).
    if (std.mem.trim(u8, xml[after_key .. start - open.len], " \t\r\n").len != 0) return null;
    const end = std.mem.findPos(u8, xml, start, "</string>") orelse return null;
    return std.mem.trim(u8, xml[start..end], " \t\r\n");
}

/// Whether a Linux kernel release string (`/proc/sys/kernel/osrelease`)
/// belongs to Windows Subsystem for Linux.
pub fn isWslKernel(release: []const u8) bool {
    return std.ascii.findIgnoreCase(release, "microsoft") != null or
        std.ascii.findIgnoreCase(release, "wsl") != null;
}

const testing = std.testing;

test "parse os-release" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ubuntu = try parseOsRelease(arena.allocator(),
        \\PRETTY_NAME="Ubuntu 24.04.1 LTS"
        \\NAME="Ubuntu"
        \\VERSION_ID="24.04"
        \\# comment
        \\ID=ubuntu
        \\ID_LIKE=debian
        \\
    );
    try testing.expectEqualStrings("ubuntu", ubuntu.id);
    try testing.expectEqualStrings("24.04", ubuntu.version_id);
    try testing.expectEqual(@as(usize, 1), ubuntu.id_like.len);
    try testing.expectEqualStrings("debian", ubuntu.id_like[0]);

    const rocky = try parseOsRelease(arena.allocator(), "ID=\"rocky\"\r\nID_LIKE=\"rhel centos fedora\"\r\nVERSION_ID='9.4'\r\n");
    try testing.expectEqualStrings("rocky", rocky.id);
    try testing.expectEqualStrings("9.4", rocky.version_id);
    try testing.expectEqual(@as(usize, 3), rocky.id_like.len);
    try testing.expectEqualStrings("fedora", rocky.id_like[2]);

    const odd = try parseOsRelease(arena.allocator(), "garbage\nID=\"unbalanced\nVERSION_ID=\"a\\\"b\"\n=x\n");
    try testing.expectEqualStrings("\"unbalanced", odd.id);
    try testing.expectEqualStrings("a\"b", odd.version_id);
}

test "plist product version" {
    const plist = "<?xml version=\"1.0\"?>\n<plist version=\"1.0\">\n<dict>\n" ++
        "\t<key>ProductName</key>\n\t<string>macOS</string>\n" ++
        "\t<key>ProductVersion</key>\n\t<string>15.2</string>\n</dict>\n</plist>\n";
    try testing.expectEqualStrings("15.2", plistProductVersion(plist).?);
    try testing.expect(plistProductVersion("<key>ProductVersion</key><key>x</key><string>1</string>") == null);
    try testing.expect(plistProductVersion("<key>ProductVersion</key><string>1") == null);
    try testing.expect(plistProductVersion("") == null);
}

test "wsl kernel detection" {
    try testing.expect(isWslKernel("5.15.153.1-microsoft-standard-WSL2"));
    try testing.expect(isWslKernel("4.4.0-19041-Microsoft"));
    try testing.expect(!isWslKernel("6.8.0-45-generic"));
}

/// A machine described by literal files, programs and variables.
const FakeProbe = struct {
    files: []const [2][]const u8 = &.{},
    programs: []const []const u8 = &.{},
    vars: []const [2][]const u8 = &.{},
    host: []const u8 = "box",
    kernel: []const u8 = "6.8.0-45-generic",

    fn lookup(pairs: []const [2][]const u8, key: []const u8) ?[]const u8 {
        for (pairs) |kv| if (std.mem.eql(u8, kv[0], key)) return kv[1];
        return null;
    }

    pub fn readFile(p: FakeProbe, _: Allocator, path: []const u8) ?[]const u8 {
        return lookup(p.files, path);
    }

    pub fn exists(p: FakeProbe, path: []const u8) bool {
        return lookup(p.files, path) != null;
    }

    pub fn findProgram(p: FakeProbe, _: Allocator, name: []const u8) bool {
        for (p.programs) |prog| if (std.mem.eql(u8, prog, name)) return true;
        return false;
    }

    pub fn env(p: FakeProbe, name: []const u8) ?[]const u8 {
        return lookup(p.vars, name);
    }

    pub fn hostname(p: FakeProbe, _: Allocator) []const u8 {
        return p.host;
    }

    pub fn kernelRelease(p: FakeProbe, _: Allocator) []const u8 {
        return p.kernel;
    }
};

fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

test "detect macOS with Homebrew" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try detect(arena.allocator(), .macos, .aarch64, FakeProbe{
        .files = &.{.{ "/System/Library/CoreServices/SystemVersion.plist", "<key>ProductVersion</key> <string>15.2</string>" }},
        .programs = &.{"brew"},
        .vars = &.{ .{ "USER", "geoffrey" }, .{ "HOME", "/Users/geoffrey" } },
        .host = "mac",
    });
    try testing.expectEqual(platform.Os.macos, f.os);
    try testing.expectEqualStrings("15.2", f.os_version);
    try testing.expectEqualStrings("arm64", f.arch);
    try testing.expectEqualStrings("brew", f.pkg.?);
    try expectStrings(&.{ "brew", "cask" }, f.pkg_managers);
    try testing.expectEqualStrings("launchd", f.service.?);
    try testing.expectEqualStrings("geoffrey", f.user);
    try testing.expectEqualStrings("/Users/geoffrey", f.home);
    try testing.expectEqualStrings("mac", f.hostname);
    try testing.expect(!f.wsl);
    try testing.expectEqualStrings("", f.distro);
}

test "detect macOS without Homebrew" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try detect(arena.allocator(), .macos, .x86_64, FakeProbe{});
    try testing.expect(f.pkg == null);
    try testing.expectEqual(@as(usize, 0), f.pkg_managers.len);
    try testing.expectEqualStrings("x86_64", f.arch);
    try testing.expectEqualStrings("", f.os_version);
}

test "detect Ubuntu on WSL" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try detect(arena.allocator(), .linux, .x86_64, FakeProbe{
        .files = &.{
            .{ "/etc/os-release", "ID=ubuntu\nID_LIKE=debian\nVERSION_ID=\"24.04\"\n" },
            .{ "/run/systemd/system", "" },
        },
        .programs = &.{"apt-get"},
        .kernel = "5.15.153.1-microsoft-standard-WSL2",
        .vars = &.{.{ "LOGNAME", "me" }},
    });
    try testing.expectEqual(platform.Os.linux, f.os);
    try testing.expect(f.wsl);
    try testing.expectEqualStrings("ubuntu", f.distro);
    try testing.expectEqualStrings("24.04", f.distro_version);
    try expectStrings(&.{"debian"}, f.distro_like);
    try testing.expectEqualStrings("apt", f.pkg.?);
    try testing.expectEqualStrings("systemd", f.service.?);
    try testing.expectEqualStrings("me", f.user);
}

test "detect prefers the distro family's package manager" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rocky = try detect(arena.allocator(), .linux, .x86_64, FakeProbe{
        .files = &.{.{ "/usr/lib/os-release", "ID=rocky\nID_LIKE=\"rhel centos fedora\"\n" }},
        .programs = &.{ "apt-get", "dnf" },
    });
    try expectStrings(&.{ "apt", "dnf" }, rocky.pkg_managers);
    try testing.expectEqualStrings("dnf", rocky.pkg.?);
    try testing.expect(rocky.service == null);

    const unknown = try detect(arena.allocator(), .linux, .aarch64, FakeProbe{
        .files = &.{.{ "/etc/os-release", "ID=gentoo\n" }},
        .programs = &.{"pacman"},
        .vars = &.{.{ "WSL_DISTRO_NAME", "Gentoo" }},
    });
    try testing.expectEqualStrings("pacman", unknown.pkg.?);
    try testing.expect(unknown.wsl);

    const bare = try detect(arena.allocator(), .linux, .aarch64, FakeProbe{});
    try testing.expect(bare.pkg == null);
    try testing.expectEqualStrings("", bare.distro);
}

test "detect Windows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try detect(arena.allocator(), .windows, .x86_64, FakeProbe{
        .programs = &.{ "choco", "winget" },
        .vars = &.{ .{ "USERNAME", "me" }, .{ "USERPROFILE", "C:\\Users\\me" } },
    });
    try testing.expectEqualStrings("winget", f.pkg.?);
    try testing.expectEqualStrings("C:\\Users\\me", f.home);
    try testing.expectEqualStrings("scm", f.service.?);
    try testing.expectEqualStrings("powershell", f.shell);

    const seven = try detect(arena.allocator(), .windows, .x86_64, FakeProbe{ .programs = &.{"pwsh"} });
    try testing.expectEqualStrings("pwsh", seven.shell);
    try testing.expect(seven.pkg == null);
}

fn sel(arena: Allocator, text: []const u8) !platform.Selector {
    var message: []const u8 = "";
    return platform.parse(arena, text, &message);
}

const ubuntu_wsl: Facts = .{
    .os = .linux,
    .wsl = true,
    .distro = "ubuntu",
    .distro_like = &.{"debian"},
    .arch = "x86_64",
    .pkg = "apt",
    .pkg_managers = &.{"apt"},
    .service = "systemd",
};

const mac: Facts = .{
    .os = .macos,
    .arch = "arm64",
    .pkg = "brew",
    .pkg_managers = &.{ "brew", "cask" },
    .service = "launchd",
};

test "selector matching" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, bool, bool }{
        // selector, matches ubuntu_wsl, matches mac
        .{ "default", true, true },
        .{ "linux", true, false },
        .{ "wsl", true, false },
        .{ "macos", false, true },
        .{ "linux.apt", true, false },
        .{ "wsl.apt", true, false },
        .{ "linux.dnf", false, false },
        .{ "linux.systemd", true, false },
        .{ "linux.ubuntu", true, false },
        .{ "linux.debian", true, false },
        .{ "linux.fedora", false, false },
        .{ "macos.brew", false, true },
        .{ "macos.cask", false, true },
        .{ "macos.launchd", false, true },
        .{ "windows", false, false },
    };
    for (cases) |c| {
        const s = try sel(a, c[0]);
        testing.expectEqual(c[1], matches(ubuntu_wsl, s)) catch |err| {
            std.debug.print("selector {s} on ubuntu_wsl\n", .{c[0]});
            return err;
        };
        testing.expectEqual(c[2], matches(mac, s)) catch |err| {
            std.debug.print("selector {s} on mac\n", .{c[0]});
            return err;
        };
    }
    try testing.expect(matchesAny(mac, &.{}));
    try testing.expect(matchesAny(mac, &.{ try sel(a, "linux"), try sel(a, "macos") }));
    try testing.expect(!matchesAny(mac, &.{try sel(a, "linux")}));
}

test "choose the most specific override" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Choice = struct { selector: platform.Selector };
    const choices = [_]Choice{
        .{ .selector = try sel(a, "default") },
        .{ .selector = try sel(a, "linux") },
        .{ .selector = try sel(a, "linux.apt") },
        .{ .selector = try sel(a, "linux.debian") },
        .{ .selector = try sel(a, "linux.ubuntu") },
        .{ .selector = try sel(a, "macos.brew") },
        .{ .selector = try sel(a, "macos.cask") },
    };
    try testing.expectEqual(@as(?usize, 3), choose(&choices, ubuntu_wsl));
    try testing.expectEqual(@as(?usize, 5), choose(&choices, mac));
    try testing.expectEqual(@as(?usize, 2), choose(choices[0..3], ubuntu_wsl));
    try testing.expectEqual(@as(?usize, 0), choose(choices[0..1], mac));
    try testing.expectEqual(@as(?usize, null), choose(choices[1..5], mac));
}

test "simulate --platform" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Facts = .{ .os = .macos, .arch = "arm64", .pkg = "brew", .pkg_managers = &.{ "brew", "cask" }, .service = "launchd", .user = "me", .home = "/Users/me" };

    const same = try simulate(a, base, try sel(a, "macos"));
    try testing.expectEqualStrings("brew", same.pkg.?);

    const apt = try simulate(a, base, try sel(a, "linux.apt"));
    try testing.expectEqual(platform.Os.linux, apt.os);
    try testing.expectEqualStrings("apt", apt.pkg.?);
    try expectStrings(&.{"apt"}, apt.pkg_managers);
    try testing.expectEqualStrings("systemd", apt.service.?);
    try testing.expectEqualStrings("me", apt.user);

    const ubuntu = try simulate(a, base, try sel(a, "wsl.ubuntu"));
    try testing.expect(ubuntu.wsl);
    try testing.expectEqualStrings("ubuntu", ubuntu.distro);
    try testing.expectEqualStrings("apt", ubuntu.pkg.?);

    const linux = try simulate(a, base, try sel(a, "linux"));
    try testing.expect(linux.pkg == null);

    const cask = try simulate(a, try simulate(a, base, try sel(a, "linux")), try sel(a, "macos.cask"));
    try testing.expectEqualStrings("brew", cask.pkg.?);
    try testing.expectEqualStrings("launchd", cask.service.?);
}

test "fuzz: choose picks a most specific match" {
    try testing.fuzz({}, fuzzChoose, .{});
}

fn fuzzChoose(_: void, smith: *testing.Smith) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const texts = [_][]const u8{ "default", "linux", "wsl", "macos", "windows", "linux.apt", "linux.dnf", "linux.ubuntu", "linux.debian", "linux.systemd", "macos.brew", "macos.cask", "wsl.apt" };
    const Choice = struct { selector: platform.Selector };
    var choices: [8]Choice = undefined;
    const n = smith.valueRangeAtMost(u8, 0, choices.len);
    for (choices[0..n]) |*c| c.* = .{ .selector = try sel(a, texts[smith.index(texts.len)]) };

    // Machine: a simulated platform from a random selector.
    const base: Facts = .{ .os = .macos, .arch = "arm64" };
    const f = try simulate(a, base, try sel(a, texts[smith.index(texts.len)]));

    if (choose(choices[0..n], f)) |i| {
        try testing.expect(matches(f, choices[i].selector));
        for (choices[0..n], 0..) |c, k| {
            if (!matches(f, c.selector)) continue;
            const better = c.selector.specificity() > choices[i].selector.specificity();
            const earlier_tie = k < i and c.selector.specificity() == choices[i].selector.specificity();
            try testing.expect(!better and !earlier_tie);
        }
    } else {
        for (choices[0..n]) |c| try testing.expect(!matches(f, c.selector));
    }
}

test "fuzz: detection on random machines" {
    try testing.fuzz({}, fuzzDetect, .{});
}

fn fuzzDetect(_: void, smith: *testing.Smith) anyerror!void {
    var os_release: [128]u8 = undefined;
    var kernel: [32]u8 = undefined;
    const all_programs = [_][]const u8{ "brew", "apt-get", "dnf", "pacman", "choco", "winget" };
    var programs: [all_programs.len][]const u8 = undefined;
    var n: usize = 0;
    for (all_programs) |prog| {
        if (smith.value(bool)) {
            programs[n] = prog;
            n += 1;
        }
    }
    const probe: FakeProbe = .{
        .files = &.{.{ "/etc/os-release", os_release[0..smith.slice(&os_release)] }},
        .programs = programs[0..n],
        .kernel = kernel[0..smith.slice(&kernel)],
    };
    const os: platform.Os = switch (smith.valueRangeAtMost(u8, 0, 2)) {
        0 => .macos,
        1 => .linux,
        else => .windows,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try detect(arena.allocator(), os, .x86_64, probe);
    try testing.expectEqual(os, f.os);
    if (f.wsl) try testing.expectEqual(platform.Os.linux, f.os);
    if (f.pkg) |pkg| {
        const listed = for (f.pkg_managers) |m| {
            if (std.mem.eql(u8, m, pkg)) break true;
        } else false;
        try testing.expect(listed);
    } else try testing.expectEqual(@as(usize, 0), f.pkg_managers.len);
}

test "fuzz: parsers never crash" {
    try testing.fuzz({}, fuzzParsers, .{});
}

fn fuzzParsers(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parseOsRelease(arena.allocator(), input);
    for (r.id_like) |w| try testing.expect(w.len > 0);
    if (plistProductVersion(input)) |v| try testing.expect(v.len <= input.len);
    _ = isWslKernel(input);
}
