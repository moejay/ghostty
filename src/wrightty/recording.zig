//! Terminal session recording for the Wrightty server.
//!
//! Supports two recording modes:
//!
//! **Session recording** (asciicast v2 format)
//! Records all PTY output into an asciicast v2 stream. Compatible with
//! asciinema for replay and sharing.
//!
//!   Recording.startSession  { sessionId, includeInput? }  -> { recordingId }
//!   Recording.stopSession   { recordingId }               -> { data, format }
//!
//! **Action recording** (replayable script)
//! Records all Input.sendText / Input.sendKeys calls into a Python or
//! CLI script that can replay the session.
//!
//!   Recording.startActions  { sessionId, format? }  -> { recordingId }
//!   Recording.stopActions   { recordingId }         -> { data, format }
//!
//! **Screen capture** (single frame)
//!
//!   Recording.captureScreen  { sessionId, format? }  -> { data, format }
//!
//! **Screen video** (multiple frames, rendered as asciicast)
//!
//!   Recording.startVideo  { sessionId, intervalMs? }  -> { recordingId }
//!   Recording.stopVideo   { recordingId }             -> { data, format }

const std = @import("std");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Recording ID
// ---------------------------------------------------------------------------

var next_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

pub fn newId() u64 {
    return next_id.fetchAdd(1, .monotonic);
}

// ---------------------------------------------------------------------------
// AsciicastEvent — one line in the asciicast v2 stream
// ---------------------------------------------------------------------------

pub const AsciicastEvent = struct {
    time: f64,    // seconds since start
    kind: u8,     // 'o' output, 'i' input
    data: []u8,   // PTY bytes, caller owns

    pub fn deinit(self: AsciicastEvent, alloc: Allocator) void {
        alloc.free(self.data);
    }
};

// ---------------------------------------------------------------------------
// Session recording (asciicast v2)
// ---------------------------------------------------------------------------

pub const SessionRecording = struct {
    id: u64,
    session_id: []const u8,
    include_input: bool,
    cols: u16,
    rows: u16,
    start_ns: i128,
    events: std.ArrayList(AsciicastEvent),
    mu: std.Thread.Mutex,

    pub fn init(alloc: Allocator, session_id: []const u8, include_input: bool, cols: u16, rows: u16) !*SessionRecording {
        const self = try alloc.create(SessionRecording);
        const sid = try alloc.dupe(u8, session_id);
        self.* = .{
            .id = newId(),
            .session_id = sid,
            .include_input = include_input,
            .cols = cols,
            .rows = rows,
            .start_ns = std.time.nanoTimestamp(),
            .events = std.ArrayList(AsciicastEvent).init(alloc),
            .mu = .{},
        };
        return self;
    }

    pub fn deinit(self: *SessionRecording, alloc: Allocator) void {
        for (self.events.items) |ev| ev.deinit(alloc);
        self.events.deinit();
        alloc.free(self.session_id);
        alloc.destroy(self);
    }

    /// Append a PTY output event. Called from the terminal read thread.
    pub fn appendOutput(self: *SessionRecording, alloc: Allocator, data: []const u8) !void {
        const now = std.time.nanoTimestamp();
        const elapsed = @as(f64, @floatFromInt(now - self.start_ns)) / 1e9;
        const copy = try alloc.dupe(u8, data);
        self.mu.lock();
        defer self.mu.unlock();
        try self.events.append(.{ .time = elapsed, .kind = 'o', .data = copy });
    }

    /// Append a user input event.
    pub fn appendInput(self: *SessionRecording, alloc: Allocator, data: []const u8) !void {
        if (!self.include_input) return;
        const now = std.time.nanoTimestamp();
        const elapsed = @as(f64, @floatFromInt(now - self.start_ns)) / 1e9;
        const copy = try alloc.dupe(u8, data);
        self.mu.lock();
        defer self.mu.unlock();
        try self.events.append(.{ .time = elapsed, .kind = 'i', .data = copy });
    }

    /// Serialise to asciicast v2 format. Caller frees result.
    pub fn toAsciicast(self: *SessionRecording, alloc: Allocator) ![]u8 {
        var buf = std.ArrayList(u8).init(alloc);
        defer buf.deinit();

        const w = buf.writer();

        // Header line (JSON object)
        try w.print(
            "{{\"version\":2,\"width\":{d},\"height\":{d},\"timestamp\":{d}," ++
                "\"title\":\"ghostty-wrightty recording\",\"env\":{{\"TERM\":\"xterm-256color\"}}}}\n",
            .{ self.cols, self.rows, @divTrunc(self.start_ns, 1_000_000_000) },
        );

        self.mu.lock();
        defer self.mu.unlock();

        for (self.events.items) |ev| {
            // Each event: [time, "o"|"i", "data"]
            try w.print("[{d:.6},\"{c}\",", .{ ev.time, ev.kind });
            // JSON-encode data string
            try w.writeByte('"');
            for (ev.data) |c| {
                switch (c) {
                    '"' => try w.writeAll("\\\""),
                    '\\' => try w.writeAll("\\\\"),
                    '\r' => try w.writeAll("\\r"),
                    '\n' => try w.writeAll("\\n"),
                    else => try w.writeByte(c),
                }
            }
            try w.writeAll("\"]\n");
        }

        return try buf.toOwnedSlice();
    }
};

// ---------------------------------------------------------------------------
// Action recording (replayable script)
// ---------------------------------------------------------------------------

pub const ActionKind = enum { send_text, send_keys };

pub const ActionEvent = struct {
    time_ms: u64,
    kind: ActionKind,
    data: []u8, // text or comma-joined key names

    pub fn deinit(self: ActionEvent, alloc: Allocator) void {
        alloc.free(self.data);
    }
};

pub const ScriptFormat = enum { python, cli };

pub const ActionRecording = struct {
    id: u64,
    session_id: []const u8,
    format: ScriptFormat,
    start_ms: u64,
    events: std.ArrayList(ActionEvent),
    mu: std.Thread.Mutex,

    pub fn init(alloc: Allocator, session_id: []const u8, format: ScriptFormat) !*ActionRecording {
        const self = try alloc.create(ActionRecording);
        const sid = try alloc.dupe(u8, session_id);
        self.* = .{
            .id = newId(),
            .session_id = sid,
            .format = format,
            .start_ms = @intCast(@divTrunc(std.time.nanoTimestamp(), 1_000_000)),
            .events = std.ArrayList(ActionEvent).init(alloc),
            .mu = .{},
        };
        return self;
    }

    pub fn deinit(self: *ActionRecording, alloc: Allocator) void {
        for (self.events.items) |ev| ev.deinit(alloc);
        self.events.deinit();
        alloc.free(self.session_id);
        alloc.destroy(self);
    }

    pub fn record(self: *ActionRecording, alloc: Allocator, kind: ActionKind, data: []const u8) !void {
        const now_ms: u64 = @intCast(@divTrunc(std.time.nanoTimestamp(), 1_000_000));
        const elapsed = now_ms -| self.start_ms;
        const copy = try alloc.dupe(u8, data);
        self.mu.lock();
        defer self.mu.unlock();
        try self.events.append(.{ .time_ms = elapsed, .kind = kind, .data = copy });
    }

    /// Generate a Python or CLI replay script.
    pub fn toScript(self: *ActionRecording, alloc: Allocator) ![]u8 {
        var buf = std.ArrayList(u8).init(alloc);
        defer buf.deinit();
        const w = buf.writer();

        self.mu.lock();
        defer self.mu.unlock();

        switch (self.format) {
            .python => {
                try w.writeAll(
                    "# ghostty-wrightty action recording\n" ++
                        "# Replay with: python3 <this_file>\n" ++
                        "import time\n" ++
                        "from wrightty import Terminal\n\n" ++
                        "term = Terminal.connect()\n\n",
                );
                var prev_ms: u64 = 0;
                for (self.events.items) |ev| {
                    if (ev.time_ms > prev_ms + 50) {
                        try w.print("time.sleep({d:.3})\n", .{@as(f64, @floatFromInt(ev.time_ms - prev_ms)) / 1000.0});
                    }
                    prev_ms = ev.time_ms;
                    switch (ev.kind) {
                        .send_text => {
                            try w.writeAll("term.send_text(\"");
                            for (ev.data) |c| switch (c) {
                                '"' => try w.writeAll("\\\""),
                                '\\' => try w.writeAll("\\\\"),
                                '\n' => try w.writeAll("\\n"),
                                '\r' => try w.writeAll("\\r"),
                                else => try w.writeByte(c),
                            };
                            try w.writeAll("\")\n");
                        },
                        .send_keys => {
                            try w.print("term.send_keys({s})\n", .{ev.data});
                        },
                    }
                }
            },
            .cli => {
                try w.writeAll("#!/bin/sh\n# ghostty-wrightty action recording\n\n");
                var prev_ms: u64 = 0;
                for (self.events.items) |ev| {
                    if (ev.time_ms > prev_ms + 50) {
                        try w.print("sleep {d:.3}\n", .{@as(f64, @floatFromInt(ev.time_ms - prev_ms)) / 1000.0});
                    }
                    prev_ms = ev.time_ms;
                    switch (ev.kind) {
                        .send_text => {
                            try w.writeAll("wrightty send-text '");
                            for (ev.data) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
                            try w.writeAll("'\n");
                        },
                        .send_keys => {
                            try w.print("wrightty send-keys {s}\n", .{ev.data});
                        },
                    }
                }
            },
        }

        return try buf.toOwnedSlice();
    }
};

// ---------------------------------------------------------------------------
// Video recording (periodic screen snapshots -> asciicast)
// ---------------------------------------------------------------------------

pub const VideoRecording = struct {
    id: u64,
    session_id: []const u8,
    interval_ms: u64,
    frames: std.ArrayList(VideoFrame),
    cols: u16,
    rows: u16,
    start_ns: i128,
    running: std.atomic.Value(bool),
    mu: std.Thread.Mutex,

    pub const VideoFrame = struct {
        time: f64,
        text: []u8,

        pub fn deinit(self: VideoFrame, alloc: Allocator) void {
            alloc.free(self.text);
        }
    };

    pub fn init(alloc: Allocator, session_id: []const u8, interval_ms: u64, cols: u16, rows: u16) !*VideoRecording {
        const self = try alloc.create(VideoRecording);
        const sid = try alloc.dupe(u8, session_id);
        self.* = .{
            .id = newId(),
            .session_id = sid,
            .interval_ms = interval_ms,
            .frames = std.ArrayList(VideoFrame).init(alloc),
            .cols = cols,
            .rows = rows,
            .start_ns = std.time.nanoTimestamp(),
            .running = std.atomic.Value(bool).init(true),
            .mu = .{},
        };
        return self;
    }

    pub fn deinit(self: *VideoRecording, alloc: Allocator) void {
        self.running.store(false, .release);
        for (self.frames.items) |f| f.deinit(alloc);
        self.frames.deinit();
        alloc.free(self.session_id);
        alloc.destroy(self);
    }

    pub fn appendFrame(self: *VideoRecording, alloc: Allocator, text: []const u8) !void {
        const now = std.time.nanoTimestamp();
        const elapsed = @as(f64, @floatFromInt(now - self.start_ns)) / 1e9;
        const copy = try alloc.dupe(u8, text);
        self.mu.lock();
        defer self.mu.unlock();
        try self.frames.append(.{ .time = elapsed, .text = copy });
    }

    /// Convert screen snapshots to asciicast v2 (each frame clears and redraws).
    pub fn toAsciicast(self: *VideoRecording, alloc: Allocator) ![]u8 {
        var buf = std.ArrayList(u8).init(alloc);
        defer buf.deinit();
        const w = buf.writer();

        try w.print(
            "{{\"version\":2,\"width\":{d},\"height\":{d},\"timestamp\":{d}," ++
                "\"title\":\"ghostty-wrightty screen recording\"}}\n",
            .{ self.cols, self.rows, @divTrunc(self.start_ns, 1_000_000_000) },
        );

        self.mu.lock();
        defer self.mu.unlock();

        for (self.frames.items) |frame| {
            // Clear screen + rewrite
            const clear = "\x1b[2J\x1b[H";
            try w.print("[{d:.6},\"o\",\"", .{frame.time});
            for (clear) |c| switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\x1b' => try w.writeAll("\\u001b"),
                else => try w.writeByte(c),
            };
            for (frame.text) |c| switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\r\\n"),
                '\r' => try w.writeAll("\\r"),
                else => try w.writeByte(c),
            };
            try w.writeAll("\"]\n");
        }

        return try buf.toOwnedSlice();
    }
};
