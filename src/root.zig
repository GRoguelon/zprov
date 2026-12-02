//! zprov core library.
const std = @import("std");
const build_options = @import("build_options");

pub const version: []const u8 = build_options.version;

test {
    std.testing.refAllDecls(@This());
}
