//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Custom `ra8-espresso-controller` `--web` preview & MCP runner reusing `ra8-emulator`'s
//! `ra8.web.serveWithRegistry` and `ra8.mcp` servers.
//!
//! Usage:
//!   zig build web -Dwith-emu=true
//!   ./zig-out/bin/ra8-espresso-controller-web --web --port 8080
//!   zig build mcp -Dwith-emu=true
//!   zig build mcp-http -Dwith-emu=true
//!
//! Serves a live `1024x600` `ER-TFT070-6` RGB565 preview of the virtual Gaggia
//! Classic E24 (`SIN035R`) with interactive rocker switches, fault-injection
//! toggles, and live plant telemetry.

const std = @import("std");
const ra8 = @import("ra8");
const parts = @import("parts");

pub const default_cpu0_elf: []const u8 = "zig-out/bin/ra8_espresso_cpu0_m85.elf";
pub const default_cpu1_elf: []const u8 = "zig-out/bin/ra8_espresso_cpu1_m33.elf";

pub fn buildRegistry() !ra8.board.BoardRegistry {
    return parts.buildRegistry();
}

pub fn resolveDefaultElf(io: std.Io, explicit_path: ?[]const u8, default_path: []const u8) ?[]const u8 {
    return explicit_path orelse if (fileExists(io, default_path)) default_path else null;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var reg = try buildRegistry();

    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    var web_mode = false;
    var mcp_http_mode = false;
    var bind: []const u8 = ra8.web.server.default_bind;
    var port: u16 = ra8.web.server.default_port;
    var cpu0_path: ?[]const u8 = null;
    var cpu1_path: ?[]const u8 = null;
    var paused = false;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--web")) {
            web_mode = true;
        } else if (std.mem.eql(u8, arg, "--mcp-http")) {
            mcp_http_mode = true;
        } else if (std.mem.eql(u8, arg, "--bind") and i + 1 < argv.len) {
            i += 1;
            bind = argv[i];
        } else if (std.mem.eql(u8, arg, "--port") and i + 1 < argv.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, argv[i], 10);
        } else if (std.mem.eql(u8, arg, "--cpu0") and i + 1 < argv.len) {
            i += 1;
            cpu0_path = argv[i];
        } else if (std.mem.eql(u8, arg, "--cpu1") and i + 1 < argv.len) {
            i += 1;
            cpu1_path = argv[i];
        } else if (std.mem.eql(u8, arg, "--paused")) {
            paused = true;
        }
    }

    if (web_mode) {
        const resolved_cpu0 = resolveDefaultElf(io, cpu0_path, default_cpu0_elf);
        const resolved_cpu1 = resolveDefaultElf(io, cpu1_path, default_cpu1_elf);
        try ra8.web.serveWithRegistry(allocator, io, &reg, .{
            .bind = bind,
            .port = port,
            .board_name = parts.part_name,
            .cpu0_elf_path = resolved_cpu0,
            .cpu1_elf_path = resolved_cpu1,
            .paused = paused,
        });
        return;
    }

    if (mcp_http_mode) {
        const code = try ra8.mcp.serveWithRegistry(allocator, io, init.environ_map, argv, &reg);
        if (code != 0) std.process.exit(code);
        return;
    }

    try ra8.mcp.runWithRegistry(allocator, io, argv, &reg);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test "web_main WebSession boots espresso CustomPart with 1024x600 ER-TFT070-6 preview and auto-resolves CPU0/CPU1 ELFs" {
    var reg = try buildRegistry();
    const ws = try ra8.web.session.WebSession.init(std.testing.allocator, .{
        .io = std.testing.io,
        .board_name = parts.part_name,
        .registry = &reg,
        .paused = true,
    });
    defer ws.deinit();

    const h = ws.handle();
    const dims = h.panelDims();
    try std.testing.expectEqual(@as(u16, 1024), dims.width);
    try std.testing.expectEqual(@as(u16, 600), dims.height);

    const status = try h.statusJson(std.testing.allocator);
    defer std.testing.allocator.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "espresso") != null);

    const frame_res = try h.framePng(std.testing.allocator, null);
    defer if (frame_res.png) |p| std.testing.allocator.free(p);
    const png = frame_res.png orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);

    // Verify default_cpu1_elf auto-resolves when built in zig-out/bin/.
    try std.testing.expectEqualStrings(
        default_cpu1_elf,
        resolveDefaultElf(std.testing.io, null, default_cpu1_elf) orelse return error.TestUnexpectedResult,
    );
}
