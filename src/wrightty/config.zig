//! Wrightty-specific configuration keys for Ghostty.
//!
//! These fields are embedded in the main Config struct via the
//! `wrightty` sub-namespace:
//!
//!   wrightty-enabled = true
//!   wrightty-host = 127.0.0.1
//!   wrightty-port = 9501

const std = @import("std");
const Allocator = std.mem.Allocator;

/// All wrightty config keys, embedded in ghostty Config as `.wrightty`.
pub const WrighttyConfig = struct {
    /// If true, the Wrightty WebSocket server starts with Ghostty.
    @"enabled": bool = false,

    /// Host address to listen on. Loopback only by default.
    host: []const u8 = "127.0.0.1",

    /// TCP port for the Wrightty WebSocket server.
    port: u16 = 9501,

    pub fn deinit(self: WrighttyConfig, alloc: Allocator) void {
        _ = self;
        _ = alloc;
        // host is a string literal — nothing to free in the default case.
        // If dynamically allocated, free here.
    }
};
