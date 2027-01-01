//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding MQTT 3.1.1 client + Home Assistant MQTT
//! Auto-Discovery and command/state/fault-alert bridge (`RA8FW-2086`).
//!
//! Exposes:
//! - `switch.espresso_power` (Standby <-> Preheat)
//! - `switch.espresso_vacation` (Vacation mode)
//! - `switch.espresso_skip_next_wake` (Skip next morning wake)
//! - `select.espresso_profile` (9-Bar Flat, Blooming, Londinium, Turbo)
//! - `sensor.espresso_boiler_temp` (UTF-8 degree Celsius unit `\xC2\xB0C`)
//! - `number.espresso_target_temp` (85.0..98.0 `\xC2\xB0C`)
//! - `sensor.espresso_shot_state` (machine / shot state)
//! - `binary_sensor.espresso_fault` (safety fault indicator)
//! plus immediate rising-edge fault alerts on `espresso/<node>/alert` (never `"none"`).

const std = @import("std");
const state = @import("state.zig");

pub const max_node_id: usize = 24;
pub const topic_buf_cap: usize = 128;
pub const payload_buf_cap: usize = 640;
pub const mqtt_tx_cap: usize = 896;
pub const mqtt_rx_cap: usize = 768;

pub const Qos = enum(u2) {
    at_most_once = 0,
    at_least_once = 1,
};

pub const WillConfig = struct {
    topic: []const u8,
    payload: []const u8,
    qos: Qos = .at_least_once,
    retain: bool = true,
};

pub const ConnectOptions = struct {
    client_id: []const u8,
    clean_session: bool = true,
    keep_alive_s: u16 = 60,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    will: ?WillConfig = null,
};

pub const MqttClient = struct {
    pub const State = enum(u8) {
        disconnected = 0,
        connecting = 1,
        connected = 2,
    };

    pub const ReceivedMessage = struct {
        topic_buf: [topic_buf_cap]u8 = @splat(0),
        topic_len: usize = 0,
        payload_buf: [payload_buf_cap]u8 = @splat(0),
        payload_len: usize = 0,

        pub fn topic(self: *const ReceivedMessage) []const u8 {
            return self.topic_buf[0..self.topic_len];
        }

        pub fn payload(self: *const ReceivedMessage) []const u8 {
            return self.payload_buf[0..self.payload_len];
        }
    };

    stream: ?state.StreamTransport = null,
    state: State = .disconnected,
    next_packet_id: u16 = 1,
    keep_alive_ms: u64 = 60_000,
    last_tx_ms: u64 = 0,
    tx_buf: [mqtt_tx_cap]u8 = @splat(0),
    rx_buf: [mqtt_rx_cap]u8 = @splat(0),
    rx_len: usize = 0,

    pub fn connect(
        self: *MqttClient,
        stream: state.StreamTransport,
        opts: ConnectOptions,
        now_ms: u64,
    ) state.NetError!void {
        var body_buf: [mqtt_tx_cap - 8]u8 = undefined;
        var bp: usize = 0;

        try writeMqttStr(&body_buf, &bp, "MQTT");
        try writeByte(&body_buf, &bp, 4);

        var flags: u8 = 0;
        if (opts.clean_session) flags |= 0x02;
        if (opts.will) |w| {
            flags |= 0x04;
            flags |= (@as(u8, @backingInt(w.qos)) << 3);
            if (w.retain) flags |= 0x20;
        }
        if (opts.username != null) flags |= 0x80;
        if (opts.password != null) flags |= 0x40;
        try writeByte(&body_buf, &bp, flags);
        try writeU16Be(&body_buf, &bp, opts.keep_alive_s);

        try writeMqttStr(&body_buf, &bp, opts.client_id);
        if (opts.will) |w| {
            try writeMqttStr(&body_buf, &bp, w.topic);
            try writeMqttStr(&body_buf, &bp, w.payload);
        }
        if (opts.username) |u| try writeMqttStr(&body_buf, &bp, u);
        if (opts.password) |p| try writeMqttStr(&body_buf, &bp, p);

        const pkt_len = try buildPacket(&self.tx_buf, 0x10, body_buf[0..bp]);
        try stream.writeAll(self.tx_buf[0..pkt_len]);

        self.stream = stream;
        self.state = .connecting;
        self.keep_alive_ms = @as(u64, opts.keep_alive_s) * 1000;
        self.last_tx_ms = now_ms;
        self.rx_len = 0;
    }

    pub fn publish(
        self: *MqttClient,
        topic: []const u8,
        payload: []const u8,
        qos: Qos,
        retain: bool,
        now_ms: u64,
    ) state.NetError!u16 {
        const stream = self.stream orelse return error.NotConnected;
        if (self.state != .connected) return error.NotConnected;

        var body_buf: [mqtt_tx_cap - 8]u8 = undefined;
        var bp: usize = 0;
        try writeMqttStr(&body_buf, &bp, topic);
        var pid: u16 = 0;
        if (qos == .at_least_once) {
            pid = self.allocPacketId();
            try writeU16Be(&body_buf, &bp, pid);
        }
        if (bp + payload.len > body_buf.len) return error.BufferTooSmall;
        @memcpy(body_buf[bp .. bp + payload.len], payload);
        bp += payload.len;

        const fixed_hdr: u8 = 0x30 |
            (@as(u8, @backingInt(qos)) << 1) |
            @as(u8, @intFromBool(retain));
        const pkt_len = try buildPacket(&self.tx_buf, fixed_hdr, body_buf[0..bp]);
        try stream.writeAll(self.tx_buf[0..pkt_len]);
        self.last_tx_ms = now_ms;
        return pid;
    }

    pub fn subscribe(
        self: *MqttClient,
        topic_filter: []const u8,
        qos: Qos,
        now_ms: u64,
    ) state.NetError!u16 {
        const stream = self.stream orelse return error.NotConnected;
        if (self.state != .connected) return error.NotConnected;

        var body_buf: [topic_buf_cap + 8]u8 = undefined;
        var bp: usize = 0;
        const pid = self.allocPacketId();
        try writeU16Be(&body_buf, &bp, pid);
        try writeMqttStr(&body_buf, &bp, topic_filter);
        try writeByte(&body_buf, &bp, @backingInt(qos));

        const pkt_len = try buildPacket(&self.tx_buf, 0x82, body_buf[0..bp]);
        try stream.writeAll(self.tx_buf[0..pkt_len]);
        self.last_tx_ms = now_ms;
        return pid;
    }

    pub fn sendPing(self: *MqttClient, now_ms: u64) state.NetError!void {
        const stream = self.stream orelse return error.NotConnected;
        if (self.state != .connected) return error.NotConnected;
        const ping = [_]u8{ 0xC0, 0x00 };
        try stream.writeAll(&ping);
        self.last_tx_ms = now_ms;
    }

    pub fn poll(
        self: *MqttClient,
        now_ms: u64,
        msg_out: ?*ReceivedMessage,
    ) state.NetError!bool {
        const stream = self.stream orelse return error.NotConnected;

        if (self.rx_len < self.rx_buf.len) {
            const n = try stream.read(self.rx_buf[self.rx_len..]);
            self.rx_len += n;
        }

        if (self.rx_len >= 2) {
            const parsed = try decodePacketHeader(self.rx_buf[0..self.rx_len]);
            if (parsed) |hdr| {
                const total = hdr.header_len + hdr.rem_len;
                if (self.rx_len >= total) {
                    const body = self.rx_buf[hdr.header_len..total];
                    const pkt_type = hdr.fixed_hdr >> 4;
                    var got_publish = false;

                    switch (pkt_type) {
                        2 => {
                            if (body.len != 2 or body[1] != 0) return error.ProtocolError;
                            self.state = .connected;
                        },
                        3 => {
                            const qos: u2 = @truncate((hdr.fixed_hdr >> 1) & 0x03);
                            if (body.len < 2) return error.ProtocolError;
                            const tlen = std.mem.readInt(u16, body[0..2], .big);
                            var off: usize = 2 + tlen;
                            if (off > body.len) return error.ProtocolError;
                            const topic_slice = body[2..off];
                            if (qos > 0) {
                                if (off + 2 > body.len) return error.ProtocolError;
                                const pid = std.mem.readInt(u16, body[off..][0..2], .big);
                                off += 2;
                                if (qos == 1) {
                                    var puback = [_]u8{ 0x40, 0x02, @intCast(pid >> 8), @intCast(pid & 0xFF) };
                                    try stream.writeAll(&puback);
                                }
                            }
                            const payload_slice = body[off..];
                            if (msg_out) |m| {
                                if (topic_slice.len > m.topic_buf.len or payload_slice.len > m.payload_buf.len) {
                                    return error.BufferTooSmall;
                                }
                                @memcpy(m.topic_buf[0..topic_slice.len], topic_slice);
                                m.topic_len = topic_slice.len;
                                @memcpy(m.payload_buf[0..payload_slice.len], payload_slice);
                                m.payload_len = payload_slice.len;
                                got_publish = true;
                            }
                        },
                        4, 9, 13 => {},
                        else => return error.ProtocolError,
                    }

                    const rem = self.rx_len - total;
                    if (rem > 0) {
                        std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[total..self.rx_len]);
                    }
                    self.rx_len = rem;
                    return got_publish;
                }
            }
        }

        if (self.state == .connected and self.keep_alive_ms > 0 and now_ms >= self.last_tx_ms + self.keep_alive_ms) {
            try self.sendPing(now_ms);
        }
        return false;
    }

    fn allocPacketId(self: *MqttClient) u16 {
        const id = self.next_packet_id;
        self.next_packet_id +%= 1;
        if (self.next_packet_id == 0) self.next_packet_id = 1;
        return id;
    }
};

const PacketHeader = struct {
    fixed_hdr: u8,
    header_len: usize,
    rem_len: usize,
};

fn decodePacketHeader(buf: []const u8) state.NetError!?PacketHeader {
    if (buf.len < 2) return null;
    var mult: usize = 1;
    var rem_len: usize = 0;
    var idx: usize = 1;
    while (true) {
        if (idx >= buf.len) return null;
        const encoded = buf[idx];
        rem_len += @as(usize, encoded & 0x7F) * mult;
        idx += 1;
        if ((encoded & 0x80) == 0) break;
        mult *= 128;
        if (idx > 4) return error.ProtocolError;
    }
    return .{
        .fixed_hdr = buf[0],
        .header_len = idx,
        .rem_len = rem_len,
    };
}

fn buildPacket(out: []u8, fixed_hdr: u8, body: []const u8) state.NetError!usize {
    var pos: usize = 0;
    if (out.len < 2) return error.BufferTooSmall;
    out[pos] = fixed_hdr;
    pos += 1;

    var x = body.len;
    while (true) {
        if (pos >= out.len) return error.BufferTooSmall;
        var byte: u8 = @intCast(x % 128);
        x /= 128;
        if (x > 0) byte |= 0x80;
        out[pos] = byte;
        pos += 1;
        if (x == 0) break;
    }
    if (pos + body.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + body.len], body);
    return pos + body.len;
}

fn writeByte(out: []u8, pos: *usize, b: u8) state.NetError!void {
    if (pos.* + 1 > out.len) return error.BufferTooSmall;
    out[pos.*] = b;
    pos.* += 1;
}

fn writeU16Be(out: []u8, pos: *usize, v: u16) state.NetError!void {
    if (pos.* + 2 > out.len) return error.BufferTooSmall;
    std.mem.writeInt(u16, out[pos.*..][0..2], v, .big);
    pos.* += 2;
}

fn writeMqttStr(out: []u8, pos: *usize, s: []const u8) state.NetError!void {
    if (s.len > std.math.maxInt(u16)) return error.BufferTooSmall;
    try writeU16Be(out, pos, @intCast(s.len));
    if (pos.* + s.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
}

pub const DiscoveryEntity = struct {
    component: []const u8,
    object_id: []const u8,
    name: []const u8,
    state_suffix: []const u8,
    cmd_suffix: ?[]const u8 = null,
    device_class: ?[]const u8 = null,
    unit: ?[]const u8 = null,
    min_val: ?[]const u8 = null,
    max_val: ?[]const u8 = null,
    step_val: ?[]const u8 = null,
    options_json: ?[]const u8 = null,
};

pub const ha_entities = [_]DiscoveryEntity{
    .{
        .component = "switch",
        .object_id = "espresso_power",
        .name = "Espresso Power",
        .state_suffix = "power/state",
        .cmd_suffix = "power/set",
    },
    .{
        .component = "switch",
        .object_id = "espresso_vacation",
        .name = "Espresso Vacation Mode",
        .state_suffix = "vacation/state",
        .cmd_suffix = "vacation/set",
    },
    .{
        .component = "switch",
        .object_id = "espresso_skip_next_wake",
        .name = "Espresso Skip Next Wake",
        .state_suffix = "skip_next/state",
        .cmd_suffix = "skip_next/set",
    },
    .{
        .component = "select",
        .object_id = "espresso_profile",
        .name = "Espresso Profile",
        .state_suffix = "profile/state",
        .cmd_suffix = "profile/set",
        .options_json = "[\"9-Bar Flat\",\"Blooming\",\"Londinium\",\"Turbo\"]",
    },
    .{
        .component = "sensor",
        .object_id = "espresso_boiler_temp",
        .name = "Espresso Boiler Temp",
        .state_suffix = "temp/state",
        .device_class = "temperature",
        .unit = "\xC2\xB0C",
    },
    .{
        .component = "number",
        .object_id = "espresso_target_temp",
        .name = "Espresso Target Temp",
        .state_suffix = "target_temp/state",
        .cmd_suffix = "target_temp/set",
        .device_class = "temperature",
        .unit = "\xC2\xB0C",
        .min_val = "85",
        .max_val = "98",
        .step_val = "0.5",
    },
    .{
        .component = "sensor",
        .object_id = "espresso_shot_state",
        .name = "Espresso Shot State",
        .state_suffix = "shot/state",
    },
    .{
        .component = "binary_sensor",
        .object_id = "espresso_fault",
        .name = "Espresso Safety Fault",
        .state_suffix = "fault/state",
        .device_class = "problem",
    },
};

pub const HaMqttBridge = struct {
    node_buf: [max_node_id]u8 = @splat(0),
    node_len: u8 = 0,
    client: MqttClient = .{},
    last_fault_flags: u32 = 0,
    alerts_sent: u32 = 0,
    discovery_published: bool = false,

    pub fn init(node_id: []const u8) state.NetError!HaMqttBridge {
        if (node_id.len == 0 or node_id.len > max_node_id) return error.InvalidAddress;
        for (node_id) |c| {
            const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
            if (!ok) return error.InvalidAddress;
        }
        var b: HaMqttBridge = .{};
        @memcpy(b.node_buf[0..node_id.len], node_id);
        b.node_len = @intCast(node_id.len);
        return b;
    }

    pub fn nodeId(self: *const HaMqttBridge) []const u8 {
        return self.node_buf[0..self.node_len];
    }

    pub fn connect(
        self: *HaMqttBridge,
        stream: state.StreamTransport,
        username: ?[]const u8,
        password: ?[]const u8,
        now_ms: u64,
    ) state.NetError!void {
        var avail_buf: [topic_buf_cap]u8 = undefined;
        const avail_topic = try self.formatBaseTopic(&avail_buf, "availability");
        try self.client.connect(stream, .{
            .client_id = self.nodeId(),
            .clean_session = true,
            .keep_alive_s = 60,
            .username = username,
            .password = password,
            .will = .{
                .topic = avail_topic,
                .payload = "offline",
                .qos = .at_least_once,
                .retain = true,
            },
        }, now_ms);
    }

    pub fn pollAndAnnounceOnline(
        self: *HaMqttBridge,
        now_ms: u64,
        msg_out: ?*MqttClient.ReceivedMessage,
    ) state.NetError!bool {
        const was_connected = self.client.state == .connected;
        const got_msg = try self.client.poll(now_ms, msg_out);
        if (!was_connected and self.client.state == .connected) {
            var avail_buf: [topic_buf_cap]u8 = undefined;
            const avail_topic = try self.formatBaseTopic(&avail_buf, "availability");
            _ = try self.client.publish(avail_topic, "online", .at_most_once, true, now_ms);
        }
        return got_msg;
    }

    pub fn publishDiscovery(self: *HaMqttBridge, now_ms: u64) state.NetError!usize {
        var count: usize = 0;
        var tbuf: [topic_buf_cap]u8 = undefined;
        var pbuf: [payload_buf_cap]u8 = undefined;
        for (ha_entities) |ent| {
            const topic = try formatDiscoveryTopic(&tbuf, ent.component, self.nodeId(), ent.object_id);
            const payload = try formatDiscoveryPayload(&pbuf, self.nodeId(), ent);
            _ = try self.client.publish(topic, payload, .at_most_once, true, now_ms);
            count += 1;
        }
        self.discovery_published = true;
        return count;
    }

    pub fn subscribeCommands(self: *HaMqttBridge, now_ms: u64) state.NetError!void {
        var tbuf: [topic_buf_cap]u8 = undefined;
        const suffixes = [_][]const u8{
            "power/set",
            "vacation/set",
            "skip_next/set",
            "target_temp/set",
            "profile/set",
        };
        for (suffixes) |suf| {
            const topic = try self.formatBaseTopic(&tbuf, suf);
            _ = try self.client.subscribe(topic, .at_most_once, now_ms);
        }
    }

    pub fn publishState(
        self: *HaMqttBridge,
        st: *const state.EspressoNetState,
        now_ms: u64,
    ) state.NetError!void {
        var tbuf: [topic_buf_cap]u8 = undefined;
        var pbuf: [64]u8 = undefined;

        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "power/state"),
            if (st.telemetry.mode.isPoweredOn()) "ON" else "OFF",
            .at_most_once,
            true,
            now_ms,
        );
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "vacation/state"),
            if (st.vacation_mode) "ON" else "OFF",
            .at_most_once,
            true,
            now_ms,
        );
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "skip_next/state"),
            if (st.skip_next_wake) "ON" else "OFF",
            .at_most_once,
            true,
            now_ms,
        );
        const prof_idx: usize = @min(@as(usize, st.telemetry.active_profile_id), state.profile_count - 1);
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "profile/state"),
            st.profiles[prof_idx].nameSlice(),
            .at_most_once,
            true,
            now_ms,
        );
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "temp/state"),
            formatFixed2(&pbuf, st.telemetry.temp_c_x100),
            .at_most_once,
            false,
            now_ms,
        );
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "target_temp/state"),
            formatFixed2(&pbuf, st.telemetry.target_temp_c_x100),
            .at_most_once,
            true,
            now_ms,
        );
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "shot/state"),
            st.telemetry.mode.asStr(),
            .at_most_once,
            false,
            now_ms,
        );
        const has_fault = state.FaultFlags.hasFatal(st.telemetry.fault_flags);
        _ = try self.client.publish(
            try self.formatBaseTopic(&tbuf, "fault/state"),
            if (has_fault) "ON" else "OFF",
            .at_most_once,
            true,
            now_ms,
        );

        // Emit alert ONLY for rising-edge fatal faults with a real (non-"none") fault code.
        const new_faults = (st.telemetry.fault_flags & ~self.last_fault_flags) & state.FaultFlags.fatal_mask;
        if (new_faults != 0) {
            const fault_code = state.FaultFlags.primaryCode(st.telemetry.fault_flags);
            if (!std.mem.eql(u8, fault_code, "none")) {
                var abuf: [160]u8 = undefined;
                const alert_json = try formatAlertPayload(&abuf, st.telemetry.fault_flags);
                _ = try self.client.publish(
                    try self.formatBaseTopic(&tbuf, "alert"),
                    alert_json,
                    .at_most_once,
                    false,
                    now_ms,
                );
                self.alerts_sent +%= 1;
            }
        }
        self.last_fault_flags = st.telemetry.fault_flags;
    }

    pub fn handleIncoming(
        self: *const HaMqttBridge,
        topic: []const u8,
        payload: []const u8,
        st: *state.EspressoNetState,
    ) bool {
        var prefix_buf: [topic_buf_cap]u8 = undefined;
        const prefix = formatPrefix(&prefix_buf, self.nodeId()) catch return false;
        if (!std.mem.startsWith(u8, topic, prefix)) return false;
        const sub = topic[prefix.len..];
        const trimmed = std.mem.trim(u8, payload, " \t\r\n");

        if (std.mem.eql(u8, sub, "power/set")) {
            if (eqlAsciiIgnoreCase(trimmed, "ON")) {
                return st.trySetPower(true);
            }
            if (eqlAsciiIgnoreCase(trimmed, "OFF")) {
                return st.trySetPower(false);
            }
            return false;
        }
        if (std.mem.eql(u8, sub, "vacation/set")) {
            if (eqlAsciiIgnoreCase(trimmed, "ON")) {
                st.vacation_mode = true;
                return st.pushCommand(.{ .kind = .set_vacation, .arg_i32 = 1 });
            }
            if (eqlAsciiIgnoreCase(trimmed, "OFF")) {
                st.vacation_mode = false;
                return st.pushCommand(.{ .kind = .set_vacation, .arg_i32 = 0 });
            }
            return false;
        }
        if (std.mem.eql(u8, sub, "skip_next/set")) {
            if (eqlAsciiIgnoreCase(trimmed, "ON")) {
                st.skip_next_wake = true;
                return st.pushCommand(.{ .kind = .skip_next_wake, .arg_i32 = 1 });
            }
            if (eqlAsciiIgnoreCase(trimmed, "OFF")) {
                st.skip_next_wake = false;
                return st.pushCommand(.{ .kind = .skip_next_wake, .arg_i32 = 0 });
            }
            return false;
        }
        if (std.mem.eql(u8, sub, "target_temp/set")) {
            const temp_x100 = parseTempCx100(trimmed) orelse return false;
            return st.setTargetTempX100(temp_x100);
        }
        if (std.mem.eql(u8, sub, "profile/set")) {
            if (trimmed.len == 1 and trimmed[0] >= '0' and trimmed[0] <= '3') {
                const idx: u8 = trimmed[0] - '0';
                st.telemetry.active_profile_id = idx;
                return st.pushCommand(.{ .kind = .select_profile, .arg_i32 = idx });
            }
            for (st.profiles, 0..) |p, idx| {
                if (eqlAsciiIgnoreCase(trimmed, p.nameSlice())) {
                    st.telemetry.active_profile_id = @intCast(idx);
                    return st.pushCommand(.{ .kind = .select_profile, .arg_i32 = @intCast(idx) });
                }
            }
            return false;
        }
        return false;
    }

    pub fn formatBaseTopic(self: *const HaMqttBridge, out: []u8, suffix: []const u8) state.NetError![]const u8 {
        var pos: usize = 0;
        try append(out, &pos, "espresso/");
        try append(out, &pos, self.nodeId());
        try append(out, &pos, "/");
        try append(out, &pos, suffix);
        return out[0..pos];
    }
};

fn formatPrefix(out: []u8, node_id: []const u8) state.NetError![]const u8 {
    var pos: usize = 0;
    try append(out, &pos, "espresso/");
    try append(out, &pos, node_id);
    try append(out, &pos, "/");
    return out[0..pos];
}

pub fn formatDiscoveryTopic(
    out: []u8,
    component: []const u8,
    node_id: []const u8,
    object_id: []const u8,
) state.NetError![]const u8 {
    var pos: usize = 0;
    try append(out, &pos, "homeassistant/");
    try append(out, &pos, component);
    try append(out, &pos, "/");
    try append(out, &pos, node_id);
    try append(out, &pos, "/");
    try append(out, &pos, object_id);
    try append(out, &pos, "/config");
    return out[0..pos];
}

pub fn formatDiscoveryPayload(
    out: []u8,
    node_id: []const u8,
    ent: DiscoveryEntity,
) state.NetError![]const u8 {
    var pos: usize = 0;
    try append(out, &pos, "{\"name\":\"");
    try append(out, &pos, ent.name);
    try append(out, &pos, "\",\"uniq_id\":\"");
    try append(out, &pos, node_id);
    try append(out, &pos, "_");
    try append(out, &pos, ent.object_id);
    try append(out, &pos, "\",\"stat_t\":\"espresso/");
    try append(out, &pos, node_id);
    try append(out, &pos, "/");
    try append(out, &pos, ent.state_suffix);
    try append(out, &pos, "\",\"avty_t\":\"espresso/");
    try append(out, &pos, node_id);
    try append(out, &pos, "/availability\"");
    if (ent.cmd_suffix) |cs| {
        try append(out, &pos, ",\"cmd_t\":\"espresso/");
        try append(out, &pos, node_id);
        try append(out, &pos, "/");
        try append(out, &pos, cs);
        try append(out, &pos, "\"");
    }
    if (ent.device_class) |dc| {
        try append(out, &pos, ",\"dev_cla\":\"");
        try append(out, &pos, dc);
        try append(out, &pos, "\"");
    }
    if (ent.unit) |u| {
        try append(out, &pos, ",\"unit_of_meas\":\"");
        try append(out, &pos, u);
        try append(out, &pos, "\"");
    }
    if (ent.min_val) |mn| {
        try append(out, &pos, ",\"min\":");
        try append(out, &pos, mn);
    }
    if (ent.max_val) |mx| {
        try append(out, &pos, ",\"max\":");
        try append(out, &pos, mx);
    }
    if (ent.step_val) |st_v| {
        try append(out, &pos, ",\"step\":");
        try append(out, &pos, st_v);
    }
    if (ent.options_json) |opts| {
        try append(out, &pos, ",\"options\":");
        try append(out, &pos, opts);
    }
    try append(out, &pos, ",\"dev\":{\"ids\":[\"");
    try append(out, &pos, node_id);
    try append(out, &pos, "\"],\"name\":\"E24 Espresso\",\"mf\":\"RA8D2\",\"mdl\":\"E24-SIN035R\"}}");
    return out[0..pos];
}

fn formatAlertPayload(out: []u8, fault_flags: u32) state.NetError![]const u8 {
    var pos: usize = 0;
    try append(out, &pos, "{\"fault\":\"");
    try append(out, &pos, state.FaultFlags.primaryCode(fault_flags));
    try append(out, &pos, "\",\"flags\":");
    try appendDecimalU32(out, &pos, fault_flags);
    try append(out, &pos, "}");
    return out[0..pos];
}

fn formatFixed2(out: []u8, val_x100: i32) []const u8 {
    var pos: usize = 0;
    const mag: u32 = @abs(val_x100);
    if (val_x100 < 0) {
        if (pos >= out.len) return out[0..0];
        out[pos] = '-';
        pos += 1;
    }
    const whole = mag / 100;
    const frac = mag % 100;
    appendDecimalU32(out, &pos, whole) catch {};
    if (pos + 3 <= out.len) {
        out[pos] = '.';
        out[pos + 1] = @intCast('0' + (frac / 10));
        out[pos + 2] = @intCast('0' + (frac % 10));
        pos += 3;
    }
    return out[0..pos];
}

fn parseTempCx100(s: []const u8) ?i32 {
    if (s.len == 0 or s.len > 8) return null;
    var whole: i32 = 0;
    var frac: i32 = 0;
    var frac_digits: u8 = 0;
    var seen_dot = false;
    var seen_digit = false;
    for (s) |c| {
        if (c == '.') {
            if (seen_dot) return null;
            seen_dot = true;
            continue;
        }
        if (c < '0' or c > '9') return null;
        seen_digit = true;
        if (!seen_dot) {
            whole = whole * 10 + (c - '0');
            if (whole > 200) return null;
        } else if (frac_digits < 2) {
            frac = frac * 10 + (c - '0');
            frac_digits += 1;
        }
    }
    if (!seen_digit) return null;
    if (frac_digits == 1) frac *= 10;
    return whole * 100 + frac;
}

fn eqlAsciiIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn append(out: []u8, pos: *usize, s: []const u8) state.NetError!void {
    if (pos.* + s.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
}

fn appendDecimalU32(out: []u8, pos: *usize, value: u32) state.NetError!void {
    var tmp: [16]u8 = undefined;
    var n: usize = 0;
    var v = value;
    if (v == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (v > 0) : (v /= 10) {
            tmp[n] = @intCast('0' + (v % 10));
            n += 1;
        }
    }
    if (pos.* + n > out.len) return error.BufferTooSmall;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[pos.* + i] = tmp[n - 1 - i];
    }
    pos.* += n;
}

test "HaMqttBridge publishes UTF-8 degree C unit, profile select discovery, and never emits none fault alert" {
    var pipe: state.MemoryPipe(8192) = .{};
    var bridge = try HaMqttBridge.init("e24_kitchen");
    var st = state.EspressoNetState.init();

    try bridge.connect(pipe.transport(), "espresso", "secret", 1000);
    try pipe.feedRx(&[_]u8{ 0x20, 0x02, 0x00, 0x00 });
    _ = try bridge.pollAndAnnounceOnline(1100, null);
    try std.testing.expectEqual(MqttClient.State.connected, bridge.client.state);

    const disc_count = try bridge.publishDiscovery(1200);
    try std.testing.expectEqual(ha_entities.len, disc_count);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "homeassistant/select/e24_kitchen/espresso_profile/config") != null);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "\"unit_of_meas\":\"\xC2\xB0C\"") != null);

    // Select profile by HA dropdown name!
    try std.testing.expect(bridge.handleIncoming("espresso/e24_kitchen/profile/set", "Blooming", &st));
    try std.testing.expectEqual(@as(u8, 1), st.telemetry.active_profile_id);

    // Rising-edge dry-fire fault publishes alert once (never "none").
    pipe.resetTx();
    st.telemetry.fault_flags = state.FaultFlags.dry_fire_dt_dt;
    try bridge.publishState(&st, 1400);
    try std.testing.expectEqual(@as(u32, 1), bridge.alerts_sent);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "\"fault\":\"dry_fire\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "\"fault\":\"none\"") == null);
}

test "RA8FW-2230: formatFixed2 handles std.math.minInt(i32) without signed negation panic" {
    var buf: [24]u8 = undefined;
    const s = formatFixed2(&buf, std.math.minInt(i32));
    try std.testing.expectEqualStrings("-21474836.48", s);
}
