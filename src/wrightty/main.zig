//! Wrightty integration for Ghostty.
//!
//! This module is the public API surface for all Wrightty-related code.
//! Import it via:
//!
//!   const wrightty = @import("wrightty/main.zig");
//!
//! Usage in App.zig:
//!
//!   // In App struct:
//!   wrightty_server: ?*wrightty.Server = null,
//!
//!   // In App.init() after loading config:
//!   if (config.wrightty.enabled) {
//!       self.wrightty_server = try wrightty.Server.init(
//!           alloc, self, config.wrightty.host, config.wrightty.port
//!       );
//!   }
//!
//!   // In App.deinit():
//!   if (self.wrightty_server) |srv| srv.deinit();

pub const Server = @import("server.zig").Server;
pub const WrighttyConfig = @import("config.zig").WrighttyConfig;
pub const recording = @import("recording.zig");
