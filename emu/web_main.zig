//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Custom `ra8-espresso` `--web` preview & MCP runner reusing `ra8-emulator`'s
//! `ra8.web.serveWithRegistry` (`RA8EMU-1607`) and `ra8.mcp` (`RA8EMU-1508/1509`).
//!
//! Usage:
//!   zig build web -Dwith-emu=true -- --port 8080
//!   zig build mcp -Dwith-emu=true
//!
//! Serves a live `1024x600` `ER-TFT070-6` RGB565 preview of the virtual Gaggia
//! Classic E24 (`SIN035R`) running both compiled `RA8D2` ELFs (`cpu0` M85 +
//! `cpu1` M33), interactive rocker switches, fault-injection toggles, and live
//! plant telemetry.

const std = @import("std");
const ra8 = @import("ra8");
const parts = @import("parts");

pub const default_cpu0_elf = "zig-out/bin/ra8_espresso_cpu0_m85.elf";
pub const default_cpu1_elf = "zig-out/bin/ra8_espresso_cpu1_m33.elf";

pub fn buildRegistry() !ra8.board.BoardRegistry {
    return parts.buildRegistry();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var reg = try buildRegistry();

    var web_mode = false;
    var mcp_http_mode = false;
    var bind: []const u8 = ra8.web.server.default_bind;
    var port: u16 = ra8.web.server.default_port;
    var cpu0_path: ?[]const u8 = null;
    var cpu1_path: ?[]const u8 = null;
    var paused = false;

    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--web")) {
            web_mode = true;
        } else if (std.mem.eql(u8, arg, "--mcp-http")) {
            mcp_http_mode = true;
        } else if (std.mem.eql(u8, arg, "--bind")) {
            if (args.next()) |v| bind = v;
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (args.next()) |v| port = try std.fmt.parseInt(u16, v, 10);
        } else if (std.mem.eql(u8, arg, "--cpu0")) {
            if (args.next()) |v| cpu0_path = v;
        } else if (std.mem.eql(u8, arg, "--cpu1")) {
            if (args.next()) |v| cpu1_path = v;
        } else if (std.mem.eql(u8, arg, "--paused")) {
            paused = true;
        }
    }

    if (web_mode) {
        // Auto-detect prebuilt RA8D2 ELFs if present in zig-out/bin/.
        const resolved_cpu0 = cpu0_path orelse if (fileExists(io, default_cpu0_elf)) default_cpu0_elf else null;
        const resolved_cpu1 = cpu1_path orelse if (fileExists(io, default_cpu1_elf)) default_cpu1_elf else null;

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
        try ra8.mcp.serveWithRegistry(allocator, io, &reg, .{
            .bind = bind,
            .port = port,
            .default_board = parts.part_name,
        });
        return;
    }

    try ra8.mcp.runWithRegistry(allocator, io, &reg, .{
        .default_board = parts.part_name,
    });
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test "web_main WebSession boots espresso CustomPart with 1024x600 ER-TFT070-6 preview" {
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

    var frame_res = try h.framePng(std.testing.allocator, null);
    defer if (frame_res.png) |p| std.testing.allocator.free(p);
    const png = frame_res.png orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}
