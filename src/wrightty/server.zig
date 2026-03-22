//! Wrightty WebSocket JSON-RPC 2.0 server embedded in Ghostty.
//!
//! This module starts a TCP listener on `wrightty_port` (default 9501) and
//! accepts WebSocket connections. Each connection gets a dedicated thread.
//! Clients send JSON-RPC 2.0 requests; the server dispatches them to handlers
//! that call into Ghostty's Surface API.
//!
//! Build flag: `-Dwrightty=true` (default true when building the GTK app)
//!
//! Socket address defaults to 127.0.0.1:9501; override with:
//!   wrightty_host = 127.0.0.1   (ghostty config key)
//!   wrightty_port = 9501         (ghostty config key)

const std = @import("std");
const Allocator = std.mem.Allocator;

const App = @import("../App.zig");
const Surface = @import("../Surface.zig");
const rec = @import("recording.zig");
const log = std.log.scoped(.wrightty);

// ---------------------------------------------------------------------------
// Active recording registry (session_id -> recording pointer)
// ---------------------------------------------------------------------------

const SessionRecMap = std.AutoHashMap(u64, *rec.SessionRecording);
const ActionRecMap = std.AutoHashMap(u64, *rec.ActionRecording);
const VideoRecMap = std.AutoHashMap(u64, *rec.VideoRecording);

/// Global recording state. Protected by rec_mu.
var rec_mu: std.Thread.Mutex = .{};
var session_recs: ?SessionRecMap = null;
var action_recs: ?ActionRecMap = null;
var video_recs: ?VideoRecMap = null;
var rec_alloc: Allocator = undefined;

fn initRecordingMaps(alloc: Allocator) void {
    if (session_recs != null) return;
    rec_alloc = alloc;
    session_recs = SessionRecMap.init(alloc);
    action_recs = ActionRecMap.init(alloc);
    video_recs = VideoRecMap.init(alloc);
}

/// Maximum clients we serve concurrently.
const max_clients = 32;

/// The server state, owned by the App thread.
pub const Server = struct {
    alloc: Allocator,
    app: *App,
    addr: std.net.Address,
    listener: std.net.Server,
    thread: std.Thread,
    running: std.atomic.Value(bool),

    pub fn init(alloc: Allocator, app: *App, host: []const u8, port: u16) !*Server {
        initRecordingMaps(alloc);
        const self = try alloc.create(Server);
        errdefer alloc.destroy(self);

        const addr = try std.net.Address.parseIp4(host, port);
        const listener = try addr.listen(.{ .reuse_address = true });

        self.* = .{
            .alloc = alloc,
            .app = app,
            .addr = addr,
            .listener = listener,
            .thread = undefined,
            .running = std.atomic.Value(bool).init(true),
        };

        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        log.info("wrightty server listening on ws://{}", .{addr});

        return self;
    }

    pub fn deinit(self: *Server) void {
        self.running.store(false, .release);
        self.listener.deinit();
        self.thread.join();
        self.alloc.destroy(self);
    }

    fn acceptLoop(self: *Server) void {
        while (self.running.load(.acquire)) {
            const conn = self.listener.accept() catch |err| {
                if (!self.running.load(.acquire)) break;
                log.warn("accept error: {}", .{err});
                continue;
            };

            const client_alloc = self.alloc;
            const app = self.app;
            const thread = std.Thread.spawn(.{}, handleClient, .{ client_alloc, app, conn }) catch |err| {
                log.warn("failed to spawn client thread: {}", .{err});
                conn.stream.close();
                continue;
            };
            thread.detach();
        }
    }
};

// ---------------------------------------------------------------------------
// WebSocket handshake
// ---------------------------------------------------------------------------

const ws_magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

fn doWebSocketHandshake(stream: std.net.Stream, alloc: Allocator) !void {
    var buf: [4096]u8 = undefined;
    var n: usize = 0;

    // Read until we see the end of the HTTP header (\r\n\r\n)
    while (n < buf.len) {
        const read = try stream.read(buf[n..]);
        if (read == 0) return error.ConnectionClosed;
        n += read;
        if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") != null) break;
    }

    const headers = buf[0..n];

    // Extract Sec-WebSocket-Key
    const key_header = "Sec-WebSocket-Key: ";
    const key_start = (std.mem.indexOf(u8, headers, key_header) orelse
        return error.BadWebSocketRequest) + key_header.len;
    const key_end = std.mem.indexOfScalarPos(u8, headers, key_start, '\r') orelse
        return error.BadWebSocketRequest;
    const client_key = headers[key_start..key_end];

    // Compute Sec-WebSocket-Accept
    var combined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ client_key, ws_magic });
    defer alloc.free(combined);

    var sha1_digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    std.crypto.hash.Sha1.hash(combined, &sha1_digest, .{});

    const accept = try std.base64.standard.Encoder.calcSize(sha1_digest.len);
    _ = accept;
    var accept_buf: [64]u8 = undefined;
    const accept_b64 = std.base64.standard.Encoder.encode(&accept_buf, &sha1_digest);

    // Send HTTP 101
    const response = try std.fmt.allocPrint(alloc,
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept_b64},
    );
    defer alloc.free(response);
    try stream.writeAll(response);
}

// ---------------------------------------------------------------------------
// WebSocket framing
// ---------------------------------------------------------------------------

const WsOpcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

/// Read one WebSocket frame. Returns the payload. Caller frees.
fn wsRecvFrame(stream: std.net.Stream, alloc: Allocator) !?[]u8 {
    var header: [2]u8 = undefined;
    try stream.readNoEof(&header);

    const fin = (header[0] & 0x80) != 0;
    _ = fin;
    const opcode: WsOpcode = @enumFromInt(header[0] & 0x0F);
    const masked = (header[1] & 0x80) != 0;
    var payload_len: u64 = header[1] & 0x7F;

    if (payload_len == 126) {
        var ext: [2]u8 = undefined;
        try stream.readNoEof(&ext);
        payload_len = std.mem.readInt(u16, &ext, .big);
    } else if (payload_len == 127) {
        var ext: [8]u8 = undefined;
        try stream.readNoEof(&ext);
        payload_len = std.mem.readInt(u64, &ext, .big);
    }

    var mask: [4]u8 = undefined;
    if (masked) try stream.readNoEof(&mask);

    if (payload_len > 1024 * 1024) return error.FrameTooLarge;

    const payload = try alloc.alloc(u8, payload_len);
    errdefer alloc.free(payload);
    try stream.readNoEof(payload);

    if (masked) {
        for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    }

    switch (opcode) {
        .close => return null,
        .ping => {
            // Send pong
            var pong = [_]u8{ 0x8A, @intCast(payload_len) };
            try stream.writeAll(&pong);
            if (payload_len > 0) try stream.writeAll(payload);
            alloc.free(payload);
            return wsRecvFrame(stream, alloc); // recurse to get next real frame
        },
        .text, .binary => return payload,
        else => {
            alloc.free(payload);
            return wsRecvFrame(stream, alloc);
        },
    }
}

/// Send a text WebSocket frame (unmasked — server-to-client).
fn wsSendText(stream: std.net.Stream, payload: []const u8) !void {
    var header: [10]u8 = undefined;
    var hlen: usize = 2;
    header[0] = 0x81; // FIN + text opcode

    if (payload.len < 126) {
        header[1] = @intCast(payload.len);
    } else if (payload.len < 65536) {
        header[1] = 126;
        std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
        hlen = 4;
    } else {
        header[1] = 127;
        std.mem.writeInt(u64, header[2..10], payload.len, .big);
        hlen = 10;
    }

    try stream.writeAll(header[0..hlen]);
    try stream.writeAll(payload);
}

// ---------------------------------------------------------------------------
// JSON-RPC 2.0 dispatcher
// ---------------------------------------------------------------------------

const JsonValue = std.json.Value;

fn jsonRpcError(alloc: Allocator, id: ?JsonValue, code: i32, message: []const u8) ![]u8 {
    const id_str = if (id) |v| blk: {
        var buf = std.ArrayList(u8).init(alloc);
        try v.jsonStringify(.{}, buf.writer());
        break :blk try buf.toOwnedSlice();
    } else try alloc.dupe(u8, "null");
    defer alloc.free(id_str);

    return try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":{s},"error":{{"code":{d},"message":"{s}"}}}}
    , .{ id_str, code, message });
}

fn jsonRpcResult(alloc: Allocator, id: ?JsonValue, result_json: []const u8) ![]u8 {
    const id_str = if (id) |v| blk: {
        var buf = std.ArrayList(u8).init(alloc);
        try v.jsonStringify(.{}, buf.writer());
        break :blk try buf.toOwnedSlice();
    } else try alloc.dupe(u8, "null");
    defer alloc.free(id_str);

    return try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":{s},"result":{s}}}
    , .{ id_str, result_json });
}

fn dispatch(alloc: Allocator, app: *App, method: []const u8, params: JsonValue, id: ?JsonValue) ![]u8 {
    if (std.mem.eql(u8, method, "Wrightty.getInfo")) {
        const result =
            \\{"info":{"version":"0.1.0","implementation":"ghostty-wrightty","capabilities":{"screenshot":["text","svg"],"maxSessions":128,"supportsResize":true,"supportsScrollback":true,"supportsMouse":false,"supportsSessionCreate":false,"supportsColorPalette":true,"supportsRawOutput":false,"supportsShellIntegration":true,"supportsRecording":true,"events":["Screen.updated","Session.exited","Terminal.bell","Terminal.titleChanged"]}}}
        ;
        return try jsonRpcResult(alloc, id, result);
    }

    if (std.mem.eql(u8, method, "Session.list")) {
        return try dispatchSessionList(alloc, app, id);
    }

    if (std.mem.eql(u8, method, "Session.getInfo")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        return try dispatchSessionGetInfo(alloc, app, session_id, id);
    }

    if (std.mem.eql(u8, method, "Screen.getText")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const trim = jsonGetBool(params, "trimTrailingWhitespace") orelse false;
        return try dispatchScreenGetText(alloc, app, session_id, trim, id);
    }

    if (std.mem.eql(u8, method, "Input.sendText")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const text = jsonGetStr(params, "text") orelse
            return jsonRpcError(alloc, id, -32602, "missing text");
        return try dispatchInputSendText(alloc, app, session_id, text, id);
    }

    if (std.mem.eql(u8, method, "Terminal.getSize")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        return try dispatchTerminalGetSize(alloc, app, session_id, id);
    }

    if (std.mem.eql(u8, method, "Terminal.resize")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const cols = jsonGetInt(params, "cols") orelse
            return jsonRpcError(alloc, id, -32602, "missing cols");
        const rows = jsonGetInt(params, "rows") orelse
            return jsonRpcError(alloc, id, -32602, "missing rows");
        return try dispatchTerminalResize(alloc, app, session_id, @intCast(cols), @intCast(rows), id);
    }

    // --- Recording domain ---

    if (std.mem.eql(u8, method, "Recording.captureScreen")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        return try dispatchCaptureScreen(alloc, app, session_id, id);
    }

    if (std.mem.eql(u8, method, "Recording.startSession")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const include_input = jsonGetBool(params, "includeInput") orelse false;
        return try dispatchStartSession(alloc, app, session_id, include_input, id);
    }

    if (std.mem.eql(u8, method, "Recording.stopSession")) {
        const recording_id_str = jsonGetStr(params, "recordingId") orelse
            return jsonRpcError(alloc, id, -32602, "missing recordingId");
        return try dispatchStopSession(alloc, recording_id_str, id);
    }

    if (std.mem.eql(u8, method, "Recording.startActions")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const fmt_str = jsonGetStr(params, "format") orelse "python";
        const fmt: rec.ScriptFormat = if (std.mem.eql(u8, fmt_str, "cli")) .cli else .python;
        return try dispatchStartActions(alloc, session_id, fmt, id);
    }

    if (std.mem.eql(u8, method, "Recording.stopActions")) {
        const recording_id_str = jsonGetStr(params, "recordingId") orelse
            return jsonRpcError(alloc, id, -32602, "missing recordingId");
        return try dispatchStopActions(alloc, recording_id_str, id);
    }

    if (std.mem.eql(u8, method, "Recording.startVideo")) {
        const session_id = jsonGetStr(params, "sessionId") orelse
            return jsonRpcError(alloc, id, -32602, "missing sessionId");
        const interval_ms = jsonGetInt(params, "intervalMs") orelse 500;
        return try dispatchStartVideo(alloc, app, session_id, @intCast(@max(interval_ms, 100)), id);
    }

    if (std.mem.eql(u8, method, "Recording.stopVideo")) {
        const recording_id_str = jsonGetStr(params, "recordingId") orelse
            return jsonRpcError(alloc, id, -32602, "missing recordingId");
        return try dispatchStopVideo(alloc, recording_id_str, id);
    }

    return jsonRpcError(alloc, id, -32601, "method not found");
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

fn jsonGetStr(val: JsonValue, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    if (v != .string) return null;
    return v.string;
}

fn jsonGetBool(val: JsonValue, key: []const u8) ?bool {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    if (v != .bool) return null;
    return v.bool;
}

fn jsonGetInt(val: JsonValue, key: []const u8) ?i64 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

// ---------------------------------------------------------------------------
// RPC method implementations
// ---------------------------------------------------------------------------

fn surfaceById(app: *App, session_id: []const u8) ?*Surface {
    const idx = std.fmt.parseInt(usize, session_id, 10) catch return null;
    if (idx >= app.surfaces.items.len) return null;
    return app.surfaces.items[idx].surface();
}

fn dispatchSessionList(alloc: Allocator, app: *App, id: ?JsonValue) ![]u8 {
    var sessions = std.ArrayList(u8).init(alloc);
    defer sessions.deinit();

    try sessions.appendSlice("[");
    for (app.surfaces.items, 0..) |surface_rt, i| {
        const surf = surface_rt.surface();
        const size = surf.screen.pages.size;
        if (i > 0) try sessions.appendSlice(",");
        try sessions.writer().print(
            \\{{"sessionId":"{d}","title":"{s}","cols":{d},"rows":{d},"running":true,"alternateScreen":false}}
        , .{ i, "ghostty", size.cols, size.rows });
    }
    try sessions.appendSlice("]");

    const result = try std.fmt.allocPrint(alloc, \\{{"sessions":{s}}}, .{sessions.items});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchSessionGetInfo(alloc: Allocator, app: *App, session_id: []const u8, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    const size = surf.screen.pages.size;
    const result = try std.fmt.allocPrint(alloc,
        \\{{"sessionId":"{s}","title":"ghostty","cols":{d},"rows":{d},"running":true,"alternateScreen":false}}
    , .{ session_id, size.cols, size.rows });
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchScreenGetText(alloc: Allocator, app: *App, session_id: []const u8, trim: bool, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    // Walk the active screen's viewport and collect visible text.
    var buf = std.ArrayList(u8).init(alloc);
    defer buf.deinit();

    const screen = &surf.screen;
    var row_it = screen.pages.rowIterator(.right_down, .{ .active = .{} }, null);
    while (row_it.next()) |row| {
        var line = std.ArrayList(u8).init(alloc);
        defer line.deinit();

        const cells = row.cells(.all);
        for (cells) |*cell| {
            if (cell.hasText()) {
                var cp_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.content.codepoint, &cp_buf) catch continue;
                try line.appendSlice(cp_buf[0..len]);
            } else {
                try line.append(' ');
            }
        }

        const line_str = if (trim)
            std.mem.trimRight(u8, line.items, " ")
        else
            line.items;

        try buf.appendSlice(line_str);
        try buf.append('\n');
    }

    // JSON-escape the text
    var json_text = std.ArrayList(u8).init(alloc);
    defer json_text.deinit();
    try json_text.append('"');
    for (buf.items) |c| {
        switch (c) {
            '"' => try json_text.appendSlice("\\\""),
            '\\' => try json_text.appendSlice("\\\\"),
            '\n' => try json_text.appendSlice("\\n"),
            '\r' => try json_text.appendSlice("\\r"),
            '\t' => try json_text.appendSlice("\\t"),
            else => try json_text.append(c),
        }
    }
    try json_text.append('"');

    const result = try std.fmt.allocPrint(alloc, \\{{"text":{s}}}, .{json_text.items});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchInputSendText(alloc: Allocator, app: *App, session_id: []const u8, text: []const u8, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    // Write directly to the PTY via the surface's write path.
    // Surface.write() sends bytes to the child process's stdin.
    surf.sendKeys(text);

    return try jsonRpcResult(alloc, id, "{}");
}

fn dispatchTerminalGetSize(alloc: Allocator, app: *App, session_id: []const u8, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    const size = surf.screen.pages.size;
    const result = try std.fmt.allocPrint(alloc, \\{{"cols":{d},"rows":{d}}}, .{ size.cols, size.rows });
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchTerminalResize(alloc: Allocator, app: *App, session_id: []const u8, cols: u16, rows: u16, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    surf.resize(.{
        .cols = cols,
        .rows = rows,
        // Keep existing pixel size
        .x_pixel = 0,
        .y_pixel = 0,
    }) catch |err| {
        log.warn("resize failed: {}", .{err});
        return jsonRpcError(alloc, id, -32603, "resize failed");
    };

    return try jsonRpcResult(alloc, id, "{}");
}

// ---------------------------------------------------------------------------
// Recording method implementations
// ---------------------------------------------------------------------------

fn dispatchCaptureScreen(alloc: Allocator, app: *App, session_id: []const u8, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");

    // Re-use getText logic
    var buf = std.ArrayList(u8).init(alloc);
    defer buf.deinit();
    const screen = &surf.screen;
    var row_it = screen.pages.rowIterator(.right_down, .{ .active = .{} }, null);
    while (row_it.next()) |row| {
        const cells = row.cells(.all);
        for (cells) |*cell| {
            if (cell.hasText()) {
                var cp_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.content.codepoint, &cp_buf) catch continue;
                try buf.appendSlice(cp_buf[0..len]);
            } else try buf.append(' ');
        }
        try buf.append('\n');
    }

    var json_text = std.ArrayList(u8).init(alloc);
    defer json_text.deinit();
    try json_text.append('"');
    for (buf.items) |c| switch (c) {
        '"' => try json_text.appendSlice("\\\""),
        '\\' => try json_text.appendSlice("\\\\"),
        '\n' => try json_text.appendSlice("\\n"),
        '\r' => try json_text.appendSlice("\\r"),
        else => try json_text.append(c),
    };
    try json_text.append('"');

    const result = try std.fmt.allocPrint(alloc, \\{{"data":{s},"format":"text"}}, .{json_text.items});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchStartSession(alloc: Allocator, app: *App, session_id: []const u8, include_input: bool, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");
    const size = surf.screen.pages.size;

    const recording = try rec.SessionRecording.init(alloc, session_id, include_input, size.cols, size.rows);

    rec_mu.lock();
    defer rec_mu.unlock();
    try session_recs.?.put(recording.id, recording);

    const result = try std.fmt.allocPrint(alloc, \\{{"recordingId":"{d}"}}, .{recording.id});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchStopSession(alloc: Allocator, recording_id_str: []const u8, id: ?JsonValue) ![]u8 {
    const rid = std.fmt.parseInt(u64, recording_id_str, 10) catch
        return jsonRpcError(alloc, id, -32602, "invalid recordingId");

    rec_mu.lock();
    const recording = session_recs.?.fetchRemove(rid);
    rec_mu.unlock();

    const r = if (recording) |kv| kv.value else
        return jsonRpcError(alloc, id, -32001, "recording not found");
    defer r.deinit(alloc);

    const cast = try r.toAsciicast(alloc);
    defer alloc.free(cast);

    // JSON-encode the asciicast text
    var json_data = std.ArrayList(u8).init(alloc);
    defer json_data.deinit();
    try json_data.append('"');
    for (cast) |c| switch (c) {
        '"' => try json_data.appendSlice("\\\""),
        '\\' => try json_data.appendSlice("\\\\"),
        '\n' => try json_data.appendSlice("\\n"),
        '\r' => try json_data.appendSlice("\\r"),
        else => try json_data.append(c),
    };
    try json_data.append('"');

    const result = try std.fmt.allocPrint(alloc, \\{{"data":{s},"format":"asciicast"}}, .{json_data.items});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchStartActions(alloc: Allocator, session_id: []const u8, fmt: rec.ScriptFormat, id: ?JsonValue) ![]u8 {
    const recording = try rec.ActionRecording.init(alloc, session_id, fmt);

    rec_mu.lock();
    defer rec_mu.unlock();
    try action_recs.?.put(recording.id, recording);

    const result = try std.fmt.allocPrint(alloc, \\{{"recordingId":"{d}"}}, .{recording.id});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchStopActions(alloc: Allocator, recording_id_str: []const u8, id: ?JsonValue) ![]u8 {
    const rid = std.fmt.parseInt(u64, recording_id_str, 10) catch
        return jsonRpcError(alloc, id, -32602, "invalid recordingId");

    rec_mu.lock();
    const recording = action_recs.?.fetchRemove(rid);
    rec_mu.unlock();

    const r = if (recording) |kv| kv.value else
        return jsonRpcError(alloc, id, -32001, "recording not found");
    defer r.deinit(alloc);

    const fmt_str = switch (r.format) { .python => "python", .cli => "cli" };
    const script = try r.toScript(alloc);
    defer alloc.free(script);

    var json_data = std.ArrayList(u8).init(alloc);
    defer json_data.deinit();
    try json_data.append('"');
    for (script) |c| switch (c) {
        '"' => try json_data.appendSlice("\\\""),
        '\\' => try json_data.appendSlice("\\\\"),
        '\n' => try json_data.appendSlice("\\n"),
        '\r' => try json_data.appendSlice("\\r"),
        else => try json_data.append(c),
    };
    try json_data.append('"');

    const result = try std.fmt.allocPrint(alloc, \\{{"data":{s},"format":"{s}"}}, .{ json_data.items, fmt_str });
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn dispatchStartVideo(alloc: Allocator, app: *App, session_id: []const u8, interval_ms: u64, id: ?JsonValue) ![]u8 {
    const surf = surfaceById(app, session_id) orelse
        return jsonRpcError(alloc, id, -32001, "session not found");
    const size = surf.screen.pages.size;

    const recording = try rec.VideoRecording.init(alloc, session_id, interval_ms, size.cols, size.rows);

    rec_mu.lock();
    defer rec_mu.unlock();
    try video_recs.?.put(recording.id, recording);

    // Spawn a thread to capture frames at the given interval
    _ = try std.Thread.spawn(.{}, videoFrameLoop, .{ alloc, app, recording });

    const result = try std.fmt.allocPrint(alloc, \\{{"recordingId":"{d}"}}, .{recording.id});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

fn videoFrameLoop(alloc: Allocator, app: *App, r: *rec.VideoRecording) void {
    while (r.running.load(.acquire)) {
        std.time.sleep(r.interval_ms * std.time.ns_per_ms);
        if (!r.running.load(.acquire)) break;

        // Read current screen text
        const surf = surfaceById(app, r.session_id) orelse break;
        var buf = std.ArrayList(u8).init(alloc);
        defer buf.deinit();
        const screen = &surf.screen;
        var row_it = screen.pages.rowIterator(.right_down, .{ .active = .{} }, null);
        while (row_it.next()) |row| {
            const cells = row.cells(.all);
            for (cells) |*cell| {
                if (cell.hasText()) {
                    var cp_buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cell.content.codepoint, &cp_buf) catch continue;
                    buf.appendSlice(cp_buf[0..len]) catch break;
                } else buf.append(' ') catch break;
            }
            buf.append('\n') catch break;
        }
        r.appendFrame(alloc, buf.items) catch {};
    }
}

fn dispatchStopVideo(alloc: Allocator, recording_id_str: []const u8, id: ?JsonValue) ![]u8 {
    const rid = std.fmt.parseInt(u64, recording_id_str, 10) catch
        return jsonRpcError(alloc, id, -32602, "invalid recordingId");

    rec_mu.lock();
    const recording = video_recs.?.fetchRemove(rid);
    rec_mu.unlock();

    const r = if (recording) |kv| kv.value else
        return jsonRpcError(alloc, id, -32001, "recording not found");
    defer r.deinit(alloc);

    const cast = try r.toAsciicast(alloc);
    defer alloc.free(cast);

    var json_data = std.ArrayList(u8).init(alloc);
    defer json_data.deinit();
    try json_data.append('"');
    for (cast) |c| switch (c) {
        '"' => try json_data.appendSlice("\\\""),
        '\\' => try json_data.appendSlice("\\\\"),
        '\n' => try json_data.appendSlice("\\n"),
        '\r' => try json_data.appendSlice("\\r"),
        else => try json_data.append(c),
    };
    try json_data.append('"');

    const result = try std.fmt.allocPrint(alloc, \\{{"data":{s},"format":"asciicast"}}, .{json_data.items});
    defer alloc.free(result);
    return try jsonRpcResult(alloc, id, result);
}

// ---------------------------------------------------------------------------
// Client handler
// ---------------------------------------------------------------------------

fn handleClient(alloc: Allocator, app: *App, conn: std.net.Server.Connection) void {
    defer conn.stream.close();

    doWebSocketHandshake(conn.stream, alloc) catch |err| {
        log.warn("WebSocket handshake failed: {}", .{err});
        return;
    };

    log.info("wrightty client connected from {}", .{conn.address});

    while (true) {
        const frame = wsRecvFrame(conn.stream, alloc) catch |err| {
            log.debug("client read error: {}", .{err});
            break;
        } orelse break; // close frame
        defer alloc.free(frame);

        // Parse JSON-RPC request
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, frame, .{}) catch {
            const err_resp = jsonRpcError(alloc, null, -32700, "parse error") catch break;
            defer alloc.free(err_resp);
            wsSendText(conn.stream, err_resp) catch break;
            continue;
        };
        defer parsed.deinit();

        const root = parsed.value;
        const method = jsonGetStr(root, "method") orelse {
            const err_resp = jsonRpcError(alloc, root.object.get("id"), -32600, "invalid request") catch break;
            defer alloc.free(err_resp);
            wsSendText(conn.stream, err_resp) catch break;
            continue;
        };

        const params = if (root == .object)
            root.object.get("params") orelse JsonValue{ .null = {} }
        else
            JsonValue{ .null = {} };

        const request_id = if (root == .object) root.object.get("id") else null;

        const response = dispatch(alloc, app, method, params, request_id) catch |err| {
            log.warn("dispatch error for {s}: {}", .{ method, err });
            break;
        };
        defer alloc.free(response);

        wsSendText(conn.stream, response) catch break;
    }

    log.info("wrightty client disconnected");
}
