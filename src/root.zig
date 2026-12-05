//! zprov core library.
const std = @import("std");
const build_options = @import("build_options");

pub const version: []const u8 = build_options.version;

pub const cli = @import("cli.zig");
pub const yaml = @import("yaml.zig");
pub const suggest = @import("suggest.zig");
pub const platform = @import("platform.zig");
pub const facts = @import("facts.zig");
pub const config = @import("config.zig");
pub const resolve = @import("resolve.zig");
pub const template = @import("template.zig");
pub const context = @import("context.zig");
pub const secrets = @import("secrets.zig");
pub const check = @import("check.zig");
pub const diff = @import("diff.zig");
pub const edit = @import("edit.zig");
pub const system = @import("system.zig");
pub const shell = @import("shell.zig");
pub const checks = @import("checks.zig");
pub const execute = @import("execute.zig");
pub const apply = @import("apply.zig");
pub const app = @import("app.zig");
pub const style = @import("style.zig");
pub const progress = @import("progress.zig");
pub const interrupt = @import("interrupt.zig");
pub const console = @import("console.zig");
pub const completion = @import("completion.zig");

test {
    std.testing.refAllDecls(@This());
}
