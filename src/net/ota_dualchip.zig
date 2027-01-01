//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-disassembly dual-chip OTA orchestrator (RA8FW-2086):
//! 1. `Ra8OtaManager`: `fw_ota`-aligned RA8D2 MRAM A/B bank staging with
//!    CRC32 + SHA-256 + signature verification, anti-rollback version floor,
//!    safe-standby reboot interlock, bank swap, and dual-core (M85 + M33)
//!    post-boot self-test with automatic rollback.
//! 2. `C6CoprocessorOta`: In-system ESP32-C6 co-processor chunked firmware
//!    update over `ra8_c6proto` / ESP-Hosted-MCU SPI with per-chunk + whole-image
//!    CRC32, transient retry, version check, and hardware recovery-bootloader fallback.

const std = @import("std");

pub const sha256_len: usize = 32;
pub const max_sig_len: usize = 64;
pub const ed25519_pubkey_len: usize = std.crypto.sign.Ed25519.PublicKey.encoded_length;
pub const ed25519_sig_len: usize = std.crypto.sign.Ed25519.Signature.encoded_length;
pub const ota_manifest_magic = "RA8OTAM1";
pub const max_ra8_image_bytes: u32 = 448 * 1024;
pub const max_c6_chunk_bytes: usize = 1024;
pub const max_unconfirmed_boots: u8 = 2;

pub const ImageType = enum(u8) {
    ra8_firmware = 1,
    c6_coprocessor = 2,
};

/// Canonical versioned OTA manifest digest binding:
///   magic ("RA8OTAM1", 8B) || image_type (u8) || version (u32 LE) ||
///   image_len (u32 LE) || image_sha256 (32B).
/// Prevents anti-rollback version-forging and RA8/C6 cross-target image replay.
pub fn computeManifestDigest(
    image_type: ImageType,
    version: u32,
    image_len: u32,
    image_sha256: *const [sha256_len]u8,
) [sha256_len]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(ota_manifest_magic);
    const kind_byte = [1]u8{@backingInt(image_type)};
    hasher.update(&kind_byte);
    var ver_le: [4]u8 = undefined;
    std.mem.writeInt(u32, &ver_le, version, .little);
    hasher.update(&ver_le);
    var len_le: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le, image_len, .little);
    hasher.update(&len_le);
    hasher.update(image_sha256);
    var out: [sha256_len]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// Verifies an Ed25519 signature over a 32-byte canonical manifest digest.
pub fn verifyEd25519Manifest(
    pubkey_bytes: *const [ed25519_pubkey_len]u8,
    manifest_digest: *const [sha256_len]u8,
    sig_bytes: []const u8,
) bool {
    if (sig_bytes.len != ed25519_sig_len) return false;
    const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(pubkey_bytes.*) catch return false;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes[0..ed25519_sig_len].*);
    sig.verify(manifest_digest, pk) catch return false;
    return true;
}

/// Fail-closed default signature verifier when no verifying key is configured.
pub fn rejectSignature(_: *anyopaque, _: *const [sha256_len]u8, _: []const u8) bool {
    return false;
}

pub const OtaError = error{
    InvalidState,
    InvalidArg,
    ImageTooLarge,
    AntiRollbackViolation,
    OffsetMismatch,
    DigestMismatch,
    SignatureInvalid,
    StorageError,
    TransportError,
    CrcMismatch,
    VersionMismatch,
    RecoveryFailed,
    UnsafeMachineState,
};

pub const Ra8Phase = enum(u8) {
    idle = 0,
    receiving = 1,
    verifying = 2,
    reboot_pending = 3,
    pending_confirm = 4,
    confirmed = 5,
    rolled_back = 6,
    failed = 7,

    pub fn asStr(self: Ra8Phase) []const u8 {
        return switch (self) {
            .idle => "idle",
            .receiving => "receiving",
            .verifying => "verifying",
            .reboot_pending => "reboot_pending",
            .pending_confirm => "pending_confirm",
            .confirmed => "confirmed",
            .rolled_back => "rolled_back",
            .failed => "failed",
        };
    }
};

pub const BankMetadata = extern struct {
    magic: u32 = 0x4F54_4142, // "OTAB"
    active_bank: u8 = 0,
    previous_bank: u8 = 0,
    pending_confirm: u8 = 0,
    unconfirmed_boots: u8 = 0,
    active_version: u32 = 1,
    min_version_floor: u32 = 1,
    staged_version: u32 = 0,
    staged_size: u32 = 0,
    staged_crc32: u32 = 0,
    staged_sha256: [sha256_len]u8 = @splat(0),
    crc32: u32 = 0,

    pub fn seal(self: *BankMetadata) void {
        self.crc32 = self.computeCrc32();
    }

    comptime {
        std.debug.assert(@offsetOf(BankMetadata, "crc32") + @sizeOf(u32) == @sizeOf(BankMetadata));
    }

    pub fn computeCrc32(self: *const BankMetadata) u32 {
        const bytes = std.mem.asBytes(self);
        return std.hash.Crc32.hash(bytes[0..@offsetOf(BankMetadata, "crc32")]);
    }

    pub fn isValid(self: *const BankMetadata) bool {
        return self.magic == 0x4F54_4142 and
            self.active_bank <= 1 and
            self.previous_bank <= 1 and
            self.crc32 == self.computeCrc32();
    }
};

pub const MramBankBackend = struct {
    ctx: *anyopaque,
    eraseBank: *const fn (ctx: *anyopaque, bank: u8) OtaError!void,
    writeBank: *const fn (ctx: *anyopaque, bank: u8, offset: u32, data: []const u8) OtaError!void,
    readBank: *const fn (ctx: *anyopaque, bank: u8, offset: u32, out: []u8) OtaError!void,
    setStartupBank: *const fn (ctx: *anyopaque, bank: u8) OtaError!void,
    verifySignature: *const fn (ctx: *anyopaque, digest: *const [sha256_len]u8, sig: []const u8) bool,
    saveMetadata: *const fn (ctx: *anyopaque, meta: *const BankMetadata) OtaError!void,
    loadMetadata: *const fn (ctx: *anyopaque) OtaError!BankMetadata,
    requestReboot: *const fn (ctx: *anyopaque) void,
    /// Optional hardware safety gate: must return true ONLY when machine is in standby and relay is open.
    isSafeToReboot: ?*const fn (ctx: *anyopaque) bool = null,
};

pub const Ra8OtaManager = struct {
    backend: MramBankBackend,
    meta: BankMetadata = .{},
    phase: Ra8Phase = .idle,
    target_bank: u8 = 1,
    expected_size: u32 = 0,
    bytes_written: u32 = 0,
    staged_version: u32 = 0,
    expected_crc32: ?u32 = null,
    expected_sha256: [sha256_len]u8 = @splat(0),
    signature: [max_sig_len]u8 = @splat(0),
    sig_len: usize = 0,
    reboots_requested: u32 = 0,

    pub fn init(backend: MramBankBackend) OtaError!Ra8OtaManager {
        var meta = try backend.loadMetadata(backend.ctx);
        if (!meta.isValid()) {
            meta = .{};
            meta.seal();
            try backend.saveMetadata(backend.ctx, &meta);
        }
        return .{
            .backend = backend,
            .meta = meta,
            .phase = if (meta.pending_confirm != 0) .pending_confirm else .idle,
        };
    }

    pub fn inactiveBank(self: *const Ra8OtaManager) u8 {
        return self.meta.active_bank ^ 1;
    }

    pub fn progressPct(self: *const Ra8OtaManager) u8 {
        if (self.expected_size == 0) return 0;
        return @intCast(@min(@as(u64, 100), (@as(u64, self.bytes_written) * 100) / self.expected_size));
    }

    pub fn begin(
        self: *Ra8OtaManager,
        total_size: u32,
        new_version: u32,
        expected_sha256: [sha256_len]u8,
        sig: []const u8,
    ) OtaError!void {
        return self.beginWithCrc(total_size, new_version, null, expected_sha256, sig);
    }

    pub fn beginWithCrc(
        self: *Ra8OtaManager,
        total_size: u32,
        new_version: u32,
        expected_crc32: ?u32,
        expected_sha256: [sha256_len]u8,
        sig: []const u8,
    ) OtaError!void {
        if (self.phase == .receiving or self.phase == .verifying) return error.InvalidState;
        if (total_size == 0 or total_size > max_ra8_image_bytes) return error.ImageTooLarge;
        if (sig.len == 0 or sig.len > max_sig_len) return error.InvalidArg;
        if (new_version < self.meta.min_version_floor) return error.AntiRollbackViolation;

        // Fail-fast signature check over the versioned manifest before erasing MRAM.
        const manifest_digest = computeManifestDigest(.ra8_firmware, new_version, total_size, &expected_sha256);
        if (!self.backend.verifySignature(self.backend.ctx, &manifest_digest, sig)) {
            return error.SignatureInvalid;
        }

        const bank = self.inactiveBank();
        try self.backend.eraseBank(self.backend.ctx, bank);

        self.target_bank = bank;
        self.expected_size = total_size;
        self.bytes_written = 0;
        self.staged_version = new_version;
        self.expected_crc32 = expected_crc32;
        self.expected_sha256 = expected_sha256;
        @memcpy(self.signature[0..sig.len], sig);
        self.sig_len = sig.len;
        self.phase = .receiving;
    }

    pub fn writeChunk(self: *Ra8OtaManager, offset: u32, data: []const u8) OtaError!void {
        if (self.phase != .receiving) return error.InvalidState;
        if (offset != self.bytes_written) return error.OffsetMismatch;
        if (data.len == 0) return;
        const end_u64: u64 = @as(u64, offset) + data.len;
        if (end_u64 > self.expected_size) return error.ImageTooLarge;

        try self.backend.writeBank(self.backend.ctx, self.target_bank, offset, data);
        self.bytes_written += @intCast(data.len);
    }

    /// Enforce safe-standby interlock (mode == standby AND relay open) before
    /// verifying image, swapping bank, and requesting reboot.
    pub fn finalizeAndCommitIfSafe(self: *Ra8OtaManager, in_standby: bool, relay_open: bool) OtaError!void {
        if (!in_standby or !relay_open) {
            return error.UnsafeMachineState;
        }
        return self.finalizeAndCommit();
    }

    pub fn finalizeAndCommit(self: *Ra8OtaManager) OtaError!void {
        if (self.backend.isSafeToReboot) |check_fn| {
            if (!check_fn(self.backend.ctx)) {
                return error.UnsafeMachineState;
            }
        }
        if (self.phase != .receiving or self.bytes_written != self.expected_size) {
            self.phase = .failed;
            return error.InvalidState;
        }
        self.phase = .verifying;

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var crc_hasher = std.hash.Crc32.init();
        var scratch: [512]u8 = undefined;
        var off: u32 = 0;
        while (off < self.expected_size) {
            const take: usize = @intCast(@min(@as(u32, scratch.len), self.expected_size - off));
            try self.backend.readBank(self.backend.ctx, self.target_bank, off, scratch[0..take]);
            hasher.update(scratch[0..take]);
            crc_hasher.update(scratch[0..take]);
            off += @intCast(take);
        }
        const actual_crc32 = crc_hasher.final();
        var actual_digest: [sha256_len]u8 = undefined;
        hasher.final(&actual_digest);

        if (self.expected_crc32) |exp_crc| {
            if (actual_crc32 != exp_crc) {
                self.phase = .failed;
                return error.CrcMismatch;
            }
        }
        if (self.staged_version < self.meta.min_version_floor) {
            self.phase = .failed;
            return error.AntiRollbackViolation;
        }
        if (!std.mem.eql(u8, &actual_digest, &self.expected_sha256)) {
            self.phase = .failed;
            return error.DigestMismatch;
        }
        const manifest_digest = computeManifestDigest(
            .ra8_firmware,
            self.staged_version,
            self.expected_size,
            &actual_digest,
        );
        if (!self.backend.verifySignature(self.backend.ctx, &manifest_digest, self.signature[0..self.sig_len])) {
            self.phase = .failed;
            return error.SignatureInvalid;
        }

        self.meta.previous_bank = self.meta.active_bank;
        self.meta.active_bank = self.target_bank;
        self.meta.pending_confirm = 1;
        self.meta.unconfirmed_boots = 0;
        self.meta.staged_version = self.staged_version;
        self.meta.staged_size = self.expected_size;
        self.meta.staged_crc32 = actual_crc32;
        self.meta.staged_sha256 = actual_digest;
        self.meta.seal();
        try self.backend.saveMetadata(self.backend.ctx, &self.meta);
        try self.backend.setStartupBank(self.backend.ctx, self.target_bank);

        self.phase = .reboot_pending;
        self.reboots_requested +%= 1;
        self.backend.requestReboot(self.backend.ctx);
    }

    pub fn postBootSelfCheck(
        self: *Ra8OtaManager,
        m85_self_test_ok: bool,
        m33_self_test_ok: bool,
    ) OtaError!Ra8Phase {
        if (self.meta.pending_confirm == 0) {
            self.phase = .confirmed;
            return .confirmed;
        }

        self.meta.unconfirmed_boots +|= 1;
        if (m85_self_test_ok and m33_self_test_ok and self.meta.unconfirmed_boots <= max_unconfirmed_boots) {
            self.meta.pending_confirm = 0;
            self.meta.active_version = self.meta.staged_version;
            if (self.meta.staged_version > self.meta.min_version_floor) {
                self.meta.min_version_floor = self.meta.staged_version;
            }
            self.meta.unconfirmed_boots = 0;
            self.meta.seal();
            try self.backend.saveMetadata(self.backend.ctx, &self.meta);
            self.phase = .confirmed;
            return .confirmed;
        }

        const good_bank = self.meta.previous_bank;
        self.meta.active_bank = good_bank;
        self.meta.pending_confirm = 0;
        self.meta.unconfirmed_boots = 0;
        self.meta.seal();
        try self.backend.saveMetadata(self.backend.ctx, &self.meta);
        try self.backend.setStartupBank(self.backend.ctx, good_bank);
        self.phase = .rolled_back;
        self.reboots_requested +%= 1;
        self.backend.requestReboot(self.backend.ctx);
        return .rolled_back;
    }
};

pub const C6Phase = enum(u8) {
    idle = 0,
    updating = 1,
    verifying = 2,
    complete = 3,
    recovering = 4,
    failed = 5,

    pub fn asStr(self: C6Phase) []const u8 {
        return switch (self) {
            .idle => "idle",
            .updating => "updating",
            .verifying => "verifying",
            .complete => "complete",
            .recovering => "recovering",
            .failed => "failed",
        };
    }
};

pub const C6Transport = struct {
    ctx: *anyopaque,
    otaBegin: *const fn (ctx: *anyopaque, total_size: u32) OtaError!void,
    otaWriteChunk: *const fn (ctx: *anyopaque, seq: u32, data: []const u8, crc32: u32) OtaError!void,
    otaEnd: *const fn (ctx: *anyopaque, expected_crc32: u32) OtaError!void,
    queryVersion: *const fn (ctx: *anyopaque) OtaError!u32,
    hardwareReset: *const fn (ctx: *anyopaque, recovery_bootloader: bool) void,
    /// Required cryptographic verifier over canonical C6 OTA manifest digest (fail-closed by default).
    verifySignature: *const fn (ctx: *anyopaque, digest: *const [sha256_len]u8, sig: []const u8) bool = &rejectSignature,
};

pub const C6CoprocessorOta = struct {
    transport: C6Transport,
    phase: C6Phase = .idle,
    active_version: u32 = 0,
    min_version_floor: u32 = 1,
    expected_version: u32 = 0,
    total_size: u32 = 0,
    bytes_sent: u32 = 0,
    next_seq: u32 = 0,
    whole_crc: std.hash.Crc32 = std.hash.Crc32.init(),
    whole_sha256: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    expected_sha256: [sha256_len]u8 = @splat(0),
    signature: [max_sig_len]u8 = @splat(0),
    sig_len: usize = 0,
    recovery_attempts: u32 = 0,

    pub fn init(transport: C6Transport) C6CoprocessorOta {
        const ver = transport.queryVersion(transport.ctx) catch 0;
        return .{
            .transport = transport,
            .active_version = ver,
            .min_version_floor = @max(@as(u32, 1), ver),
        };
    }

    pub fn begin(
        self: *C6CoprocessorOta,
        total_size: u32,
        target_version: u32,
        expected_sha256: [sha256_len]u8,
        sig: []const u8,
    ) OtaError!void {
        if (total_size == 0 or total_size > 2 * 1024 * 1024) return error.ImageTooLarge;
        if (sig.len == 0 or sig.len > max_sig_len) return error.InvalidArg;
        if (target_version < self.min_version_floor) return error.AntiRollbackViolation;

        // Verify signed manifest BEFORE starting C6 flash transfer.
        const manifest_digest = computeManifestDigest(.c6_coprocessor, target_version, total_size, &expected_sha256);
        if (!self.transport.verifySignature(self.transport.ctx, &manifest_digest, sig)) {
            return error.SignatureInvalid;
        }

        try self.transport.otaBegin(self.transport.ctx, total_size);
        self.total_size = total_size;
        self.expected_version = target_version;
        self.bytes_sent = 0;
        self.next_seq = 0;
        self.whole_crc = std.hash.Crc32.init();
        self.whole_sha256 = std.crypto.hash.sha2.Sha256.init(.{});
        self.expected_sha256 = expected_sha256;
        @memcpy(self.signature[0..sig.len], sig);
        self.sig_len = sig.len;
        self.phase = .updating;
    }

    pub fn sendData(self: *C6CoprocessorOta, data: []const u8) OtaError!void {
        if (self.phase != .updating) return error.InvalidState;
        if (@as(u64, self.bytes_sent) + data.len > self.total_size) return error.ImageTooLarge;

        var pos: usize = 0;
        while (pos < data.len) {
            const take = @min(max_c6_chunk_bytes, data.len - pos);
            const slice = data[pos .. pos + take];
            const chunk_crc = std.hash.Crc32.hash(slice);
            self.transport.otaWriteChunk(self.transport.ctx, self.next_seq, slice, chunk_crc) catch {
                self.transport.otaWriteChunk(self.transport.ctx, self.next_seq, slice, chunk_crc) catch |err| {
                    self.phase = .failed;
                    return err;
                };
            };
            self.whole_crc.update(slice);
            self.whole_sha256.update(slice);
            self.next_seq +%= 1;
            self.bytes_sent += @intCast(take);
            pos += take;
        }
    }

    pub fn finalizeAndVerify(self: *C6CoprocessorOta) OtaError!u32 {
        if (self.phase != .updating or self.bytes_sent != self.total_size) {
            self.phase = .failed;
            return error.InvalidState;
        }
        self.phase = .verifying;

        if (self.expected_version < self.min_version_floor) {
            self.phase = .failed;
            return error.AntiRollbackViolation;
        }

        var actual_digest: [sha256_len]u8 = undefined;
        self.whole_sha256.final(&actual_digest);
        if (!std.mem.eql(u8, &actual_digest, &self.expected_sha256)) {
            self.phase = .failed;
            return error.DigestMismatch;
        }
        const manifest_digest = computeManifestDigest(
            .c6_coprocessor,
            self.expected_version,
            self.total_size,
            &actual_digest,
        );
        if (!self.transport.verifySignature(self.transport.ctx, &manifest_digest, self.signature[0..self.sig_len])) {
            self.phase = .failed;
            return error.SignatureInvalid;
        }

        const crc_final = self.whole_crc.final();
        self.transport.otaEnd(self.transport.ctx, crc_final) catch |err| {
            self.phase = .failed;
            return err;
        };
        self.transport.hardwareReset(self.transport.ctx, false);
        const reported = self.transport.queryVersion(self.transport.ctx) catch {
            return self.triggerRecovery();
        };
        if (self.expected_version != 0 and reported != self.expected_version) {
            self.phase = .failed;
            return error.VersionMismatch;
        }
        self.active_version = reported;
        if (reported > self.min_version_floor) {
            self.min_version_floor = reported;
        }
        self.phase = .complete;
        return reported;
    }

    pub fn triggerRecovery(self: *C6CoprocessorOta) OtaError!u32 {
        self.phase = .recovering;
        self.recovery_attempts +%= 1;
        self.transport.hardwareReset(self.transport.ctx, true);
        const ver = self.transport.queryVersion(self.transport.ctx) catch {
            self.phase = .failed;
            return error.RecoveryFailed;
        };
        self.active_version = ver;
        return ver;
    }
};

fn repeatTestBytes(comptime pat: []const u8, comptime n: usize) [pat.len * n]u8 {
    var out: [pat.len * n]u8 = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        @memcpy(out[i * pat.len .. (i + 1) * pat.len], pat);
    }
    return out;
}

const MockMram = struct {
    banks: [2][4096]u8 = .{ @splat(0xFF), @splat(0xFF) },
    startup_bank: u8 = 0,
    meta: BankMetadata = .{},
    meta_initialized: bool = false,
    allow_sig: bool = true,
    safe_standby: bool = true,
    reboots: u32 = 0,

    fn backend(self: *MockMram) MramBankBackend {
        return .{
            .ctx = self,
            .eraseBank = eraseBank,
            .writeBank = writeBank,
            .readBank = readBank,
            .setStartupBank = setStartupBank,
            .verifySignature = verifySignature,
            .saveMetadata = saveMetadata,
            .loadMetadata = loadMetadata,
            .requestReboot = requestReboot,
            .isSafeToReboot = isSafeToReboot,
        };
    }

    fn eraseBank(ctx: *anyopaque, bank: u8) OtaError!void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        @memset(&self.banks[bank], 0xFF);
    }
    fn writeBank(ctx: *anyopaque, bank: u8, offset: u32, data: []const u8) OtaError!void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        if (offset + data.len > self.banks[bank].len) return error.StorageError;
        @memcpy(self.banks[bank][offset .. offset + data.len], data);
    }
    fn readBank(ctx: *anyopaque, bank: u8, offset: u32, out: []u8) OtaError!void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        if (offset + out.len > self.banks[bank].len) return error.StorageError;
        @memcpy(out, self.banks[bank][offset .. offset + out.len]);
    }
    fn setStartupBank(ctx: *anyopaque, bank: u8) OtaError!void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        self.startup_bank = bank;
    }
    fn verifySignature(ctx: *anyopaque, _: *const [sha256_len]u8, _: []const u8) bool {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        return self.allow_sig;
    }
    fn saveMetadata(ctx: *anyopaque, meta: *const BankMetadata) OtaError!void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        self.meta = meta.*;
        self.meta_initialized = true;
    }
    fn loadMetadata(ctx: *anyopaque) OtaError!BankMetadata {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        if (!self.meta_initialized) {
            self.meta = .{};
            self.meta.seal();
            self.meta_initialized = true;
        }
        return self.meta;
    }
    fn requestReboot(ctx: *anyopaque) void {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        self.reboots += 1;
    }
    fn isSafeToReboot(ctx: *anyopaque) bool {
        const self: *MockMram = @ptrCast(@alignCast(ctx));
        return self.safe_standby;
    }
};

test "RA8D2 OTA enforces safe-standby reboot interlock before swapping banks" {
    var mram: MockMram = .{};
    var mgr = try Ra8OtaManager.init(mram.backend());
    const image = &repeatTestBytes("RA8D2_SAFE_STANDBY_IMAGE_DATA___", 16);
    var digest: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image, &digest, .{});
    const sig = @as([64]u8, @splat(0xA5));

    try mgr.begin(image.len, 2, digest, &sig);
    try mgr.writeChunk(0, image);

    // Reject if not in standby or relay closed!
    try std.testing.expectError(error.UnsafeMachineState, mgr.finalizeAndCommitIfSafe(false, true));
    try std.testing.expectError(error.UnsafeMachineState, mgr.finalizeAndCommitIfSafe(true, false));
    mram.safe_standby = false;
    try std.testing.expectError(error.UnsafeMachineState, mgr.finalizeAndCommit());
    try std.testing.expectEqual(@as(u32, 0), mram.reboots);

    // Succeeds once in safe standby with relay open.
    mram.safe_standby = true;
    try mgr.finalizeAndCommitIfSafe(true, true);
    try std.testing.expectEqual(@as(u32, 1), mram.reboots);
    try std.testing.expectEqual(@as(u8, 1), mram.startup_bank);
}

test "RA8D2 OTA enforces 448 KiB MRAM slot limit matching linker_contract" {
    var mram: MockMram = .{};
    var mgr = try Ra8OtaManager.init(mram.backend());
    const digest: [sha256_len]u8 = @splat(0x22);
    const sig: [64]u8 = @splat(0x33);

    try std.testing.expectEqual(@as(u32, 448 * 1024), max_ra8_image_bytes);
    try std.testing.expectError(
        error.ImageTooLarge,
        mgr.begin(max_ra8_image_bytes + 1, 2, digest, &sig),
    );
    try mgr.begin(max_ra8_image_bytes, 2, digest, &sig);
    try std.testing.expectEqual(Ra8Phase.receiving, mgr.phase);
}

test "RA8FW-2202: RA8 OTA binds version/type/len into Ed25519 manifest and blocks forged-version replay" {
    const Ed25519 = std.crypto.sign.Ed25519;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x42));
    const pk_bytes = kp.public_key.toBytes();

    const SignedMram = struct {
        inner: MockMram = .{},
        pubkey: [ed25519_pubkey_len]u8,

        fn verify(ctx: *anyopaque, digest: *const [sha256_len]u8, sig: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return verifyEd25519Manifest(&s.pubkey, digest, sig);
        }
        fn erase(ctx: *anyopaque, bank: u8) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.eraseBank(&s.inner, bank);
        }
        fn write(ctx: *anyopaque, bank: u8, off: u32, data: []const u8) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.writeBank(&s.inner, bank, off, data);
        }
        fn read(ctx: *anyopaque, bank: u8, off: u32, out: []u8) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.readBank(&s.inner, bank, off, out);
        }
        fn setBank(ctx: *anyopaque, bank: u8) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.setStartupBank(&s.inner, bank);
        }
        fn saveM(ctx: *anyopaque, m: *const BankMetadata) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.saveMetadata(&s.inner, m);
        }
        fn loadM(ctx: *anyopaque) OtaError!BankMetadata {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return MockMram.loadMetadata(&s.inner);
        }
        fn reboot(ctx: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            MockMram.requestReboot(&s.inner);
        }
        fn backend(self: *@This()) MramBankBackend {
            return .{
                .ctx = self,
                .eraseBank = erase,
                .writeBank = write,
                .readBank = read,
                .setStartupBank = setBank,
                .verifySignature = verify,
                .saveMetadata = saveM,
                .loadMetadata = loadM,
                .requestReboot = reboot,
            };
        }
    };

    var mram = SignedMram{ .pubkey = pk_bytes };
    var mgr = try Ra8OtaManager.init(mram.backend());
    const img_v2 = &repeatTestBytes("RA8D2_SIGNED_MANIFEST_V2_PAYLOAD", 16);
    var digest_v2: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(img_v2, &digest_v2, .{});

    // Sign valid v2 manifest for RA8.
    const man_v2 = computeManifestDigest(.ra8_firmware, 2, img_v2.len, &digest_v2);
    const sig_v2 = (try kp.sign(&man_v2, null)).toBytes();

    // Attack 1: Replay v2 signature with forged version = 0xFFFF_FFFF -> MUST reject!
    try std.testing.expectError(
        error.SignatureInvalid,
        mgr.begin(img_v2.len, 0xFFFF_FFFF, digest_v2, &sig_v2),
    );

    // Attack 2: Cross-target C6 manifest fed to RA8 -> MUST reject!
    const man_c6 = computeManifestDigest(.c6_coprocessor, 2, img_v2.len, &digest_v2);
    const sig_c6 = (try kp.sign(&man_c6, null)).toBytes();
    try std.testing.expectError(
        error.SignatureInvalid,
        mgr.begin(img_v2.len, 2, digest_v2, &sig_c6),
    );

    // Valid v2 install + post-boot confirmation advances floor to 2.
    try mgr.begin(img_v2.len, 2, digest_v2, &sig_v2);
    try mgr.writeChunk(0, img_v2);
    try mgr.finalizeAndCommit();
    try std.testing.expectEqual(Ra8Phase.confirmed, try mgr.postBootSelfCheck(true, true));
    try std.testing.expectEqual(@as(u32, 2), mgr.meta.min_version_floor);

    // Attack 3: Downgrade to signed v1 below floor -> MUST reject with AntiRollbackViolation!
    const man_v1 = computeManifestDigest(.ra8_firmware, 1, img_v2.len, &digest_v2);
    const sig_v1 = (try kp.sign(&man_v1, null)).toBytes();
    try std.testing.expectError(
        error.AntiRollbackViolation,
        mgr.begin(img_v2.len, 1, digest_v2, &sig_v1),
    );
}

test "RA8FW-2202: C6 coprocessor OTA rejects unsigned/tampered/downgraded images and verifies Ed25519 manifest" {
    const Ed25519 = std.crypto.sign.Ed25519;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x77));
    const pk_bytes = kp.public_key.toBytes();

    const MockC6 = struct {
        ver: u32 = 10,
        next_ver: u32 = 11,
        begins: u32 = 0,
        ends: u32 = 0,
        pubkey: [ed25519_pubkey_len]u8,

        fn otaBegin(ctx: *anyopaque, _: u32) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.begins += 1;
        }
        fn otaWrite(_: *anyopaque, _: u32, _: []const u8, _: u32) OtaError!void {}
        fn otaEnd(ctx: *anyopaque, _: u32) OtaError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.ends += 1;
        }
        fn queryVer(ctx: *anyopaque) OtaError!u32 {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return s.ver;
        }
        fn reset(ctx: *anyopaque, _: bool) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.ver = s.next_ver;
        }
        fn verify(ctx: *anyopaque, digest: *const [sha256_len]u8, sig: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return verifyEd25519Manifest(&s.pubkey, digest, sig);
        }
        fn transport(self: *@This()) C6Transport {
            return .{
                .ctx = self,
                .otaBegin = otaBegin,
                .otaWriteChunk = otaWrite,
                .otaEnd = otaEnd,
                .queryVersion = queryVer,
                .hardwareReset = reset,
                .verifySignature = verify,
            };
        }
    };

    var hw = MockC6{ .pubkey = pk_bytes };
    var c6 = C6CoprocessorOta.init(hw.transport());
    const img = &repeatTestBytes("ESP32C6_SIGNED_IMAGE_DATA_______", 16);
    var digest: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(img, &digest, .{});

    // Unsigned / forged signature rejected BEFORE otaBegin!
    const bad_sig: [64]u8 = @splat(0xEE);
    try std.testing.expectError(error.SignatureInvalid, c6.begin(img.len, 11, digest, &bad_sig));
    try std.testing.expectEqual(@as(u32, 0), hw.begins);

    // Anti-rollback floor prevents version 9 < active 10!
    const man9 = computeManifestDigest(.c6_coprocessor, 9, img.len, &digest);
    const sig9 = (try kp.sign(&man9, null)).toBytes();
    try std.testing.expectError(error.AntiRollbackViolation, c6.begin(img.len, 9, digest, &sig9));

    // Tampered chunk data fails DigestMismatch BEFORE otaEnd!
    const man11 = computeManifestDigest(.c6_coprocessor, 11, img.len, &digest);
    const sig11 = (try kp.sign(&man11, null)).toBytes();
    try c6.begin(img.len, 11, digest, &sig11);
    var tampered = img.*;
    tampered[0] ^= 0xFF;
    try c6.sendData(&tampered);
    try std.testing.expectError(error.DigestMismatch, c6.finalizeAndVerify());
    try std.testing.expectEqual(@as(u32, 0), hw.ends);

    // Clean signed transfer succeeds and advances min_version_floor to 11.
    try c6.begin(img.len, 11, digest, &sig11);
    try c6.sendData(img);
    try std.testing.expectEqual(@as(u32, 11), try c6.finalizeAndVerify());
    try std.testing.expectEqual(@as(u32, 11), c6.min_version_floor);
}
